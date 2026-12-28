# frozen_string_literal: true

# Machine-readable compatibility report builder, validator, ledger consumer, and
# support-table renderer for Spinel + CRuby verification results.
#
# Zero non-stdlib dependencies; never modifies production gem dependencies.

require "digest"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "time"
require "tmpdir"

module CompatReport
  SCHEMA_VERSION = 1
  STAGE_NAMES = %w[compile load behavior].freeze
  VALID_STAGE_STATUSES = %w[pass fail not_run skipped unsupported].freeze
  SHA256_RE = /\Asha256:[0-9a-f]{64}\z/
  FULL_SHA_RE = /\A[0-9a-f]{40}\z/

  module_function

  def platform_id = RUBY_PLATFORM

  def uname_string
    out, _err, status = Open3.capture3("uname", "-srm")
    status.success? ? out.strip : RUBY_PLATFORM
  end

  def normalize_repo(repo)
    return nil if repo.nil?

    s = repo.to_s.strip
    return nil if s.empty? || s.casecmp("unknown").zero?

    s = s.sub(/\Agit@github\.com:/, "https://github.com/")
    s = "https://github.com/#{s}" if s.match?(%r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z})
    s.sub(/\.git\z/, "")
  end

  # Compute a deterministic SHA-256 over a sorted list of [relpath, bytes] pairs.
  def digest_entries(entries)
    sha = Digest::SHA256.new
    entries.sort_by(&:first).each do |relpath, bytes|
      file_sha = Digest::SHA256.hexdigest(bytes)
      sha.update("#{relpath}\0#{bytes.bytesize}\0#{file_sha}\n")
    end
    "sha256:#{sha.hexdigest}"
  end

  # Deterministic source digest over files rooted at `root`.
  def digest_files(root, relpaths)
    entries = relpaths.uniq.sort.map do |rel|
      full = File.join(root, rel)
      raise ArgumentError, "Missing file for source digest: #{full}" unless File.file?(full)

      [rel, File.binread(full)]
    end
    digest_entries(entries)
  end

  # Deterministic source digest over the packaged data.tar.gz inside a .gem file,
  # plus the .gem archive's own SHA-256 artifact digest.
  def digest_gem_archive(gem_path)
    raise ArgumentError, "Missing gem archive: #{gem_path}" unless File.file?(gem_path)

    artifact_digest = "sha256:#{Digest::SHA256.file(gem_path).hexdigest}"
    list_out, err, st = Open3.capture3("sh", "-c", 'tar -xOf "$1" data.tar.gz | tar -tz', "--", gem_path)
    raise "Failed to list #{gem_path}: #{err}" unless st.success?

    files = list_out.lines.map(&:strip).reject { |l| l.empty? || l.end_with?("/") }.sort
    Dir.mktmpdir("compat-digest-") do |tmp|
      _out, xerr, xst = Open3.capture3("sh", "-c", 'tar -xOf "$1" data.tar.gz | tar -xz -C "$2"', "--", gem_path, tmp)
      raise "Failed to extract #{gem_path}: #{xerr}" unless xst.success?

      entries = files.filter_map do |rel|
        clean = rel.sub(%r{\A\./}, "")
        full = File.join(tmp, clean)
        next unless File.file?(full)

        [clean, File.binread(full)]
      end
      {
        "source_digest" => digest_entries(entries),
        "artifact_digest" => artifact_digest,
        "packaged_files" => entries.map(&:first)
      }
    end
  end

  # Resolve compiler provenance from SPINEL_ROOT (or the spinel binary's parent checkout),
  # explicit overrides, and `spinel --version`. Never guesses a repository silently.
  def resolve_compiler(spinel_bin:, spinel_root: nil, compiler_repo: nil, compiler_rev: nil)
    ver_out, _ver_err, ver_st = Open3.capture3(spinel_bin, "--version")
    version_string = ver_st.success? ? ver_out.strip : nil
    reported_short = version_string && version_string[/\(([0-9a-f]{7,40})\)/, 1]

    inferred_root = spinel_root
    if inferred_root.nil? || inferred_root.empty?
      real_bin = begin
        File.realpath(spinel_bin)
      rescue StandardError
        spinel_bin
      end
      candidate = File.expand_path("..", File.dirname(real_bin))
      inferred_root = candidate if File.exist?(File.join(candidate, ".git"))
    end

    git_rev = nil
    git_repo = nil
    provenance_notes = []

    if inferred_root && !inferred_root.empty? && File.exist?(File.join(inferred_root, ".git"))
      rev_out, _e, rev_st = Open3.capture3("git", "-C", inferred_root, "rev-parse", "HEAD")
      git_rev = rev_out.strip if rev_st.success? && rev_out.strip.match?(FULL_SHA_RE)

      # Verify which remote actually contains HEAD instead of blindly assuming `origin`.
      br_out, _e, br_st = Open3.capture3("git", "-C", inferred_root, "branch", "-r", "--contains", "HEAD")
      containing_remotes = if br_st.success?
                             br_out.lines.map { |l| l.strip.split("/").first }.compact.uniq
                           else
                             []
                           end
      chosen_remote = if containing_remotes.include?("origin")
                        "origin"
                      elsif !containing_remotes.empty?
                        containing_remotes.first
                      end
      if chosen_remote
        url_out, _e, url_st = Open3.capture3("git", "-C", inferred_root, "remote", "get-url", chosen_remote)
        git_repo = normalize_repo(url_out.strip) if url_st.success?
      else
        provenance_notes << "checkout HEAD is not contained in any configured git remote"
      end

      if git_rev && reported_short && !git_rev.start_with?(reported_short)
        provenance_notes << "spinel binary reports #{reported_short} but checkout HEAD is #{git_rev}"
        git_rev = nil
      end
    end

    final_repo = normalize_repo(compiler_repo) || git_repo
    final_rev = (compiler_rev && !compiler_rev.empty? ? compiler_rev.strip : nil) || git_rev
    if final_rev && reported_short && !final_rev.start_with?(reported_short)
      provenance_notes << "explicit compiler_rev #{final_rev} does not match spinel --version (#{reported_short})"
      final_rev = nil
    end

    {
      "name" => "spinel",
      "repository" => final_repo,
      "revision" => final_rev,
      "reported_short_revision" => reported_short,
      "version_string" => version_string,
      "cruby_version" => RUBY_DESCRIPTION,
      "provenance_notes" => provenance_notes
    }
  end

  def empty_stage(status = "not_run") = { "status" => status, "checks" => [] }

  def build_stage(checks:, explicit_status: nil)
    return { "status" => explicit_status, "checks" => [] } if explicit_status && checks.empty?
    return { "status" => "not_run", "checks" => [] } if checks.empty?

    statuses = checks.map { |c| c["status"] }
    derived = if statuses.include?("fail")
                "fail"
              elsif statuses.all? { |s| s == "unsupported" }
                "unsupported"
              elsif statuses.all? { |s| s == "skipped" }
                "skipped"
              elsif statuses.all? { |s| s == "pass" }
                "pass"
              elsif statuses.include?("not_run") || statuses.include?("skipped") || statuses.include?("unsupported")
                # Never infer a pass if any check in the stage was skipped/unsupported/not_run
                # unless explicitly segregated into unsupported_or_skipped.
                "not_run"
              else
                "fail"
              end
    { "status" => explicit_status || derived, "checks" => checks }
  end

  def claim_key_for(report)
    subj = report["subject"] || {}
    comp = report["compiler"] || {}
    env = report["environment"] || {}
    companions = Array(subj["companions"]).map do |c|
      [c["gem"], c["version"], c["source_digest"]]
    end.sort
    payload = {
      "gem" => subj["gem"],
      "version" => subj["version"],
      "source_digest" => subj["source_digest"],
      "companions" => companions,
      "compiler_repository" => normalize_repo(comp["repository"]),
      "compiler_revision" => comp["revision"],
      "target" => env["target"],
      "platform" => env["platform"],
      "adapter" => env["adapter"]
    }
    "sha256:#{Digest::SHA256.hexdigest(JSON.generate(payload))}"
  end

  # Pure, strict evaluator: NEVER infers a pass from missing evidence.
  def evaluate(report)
    subj = report["subject"] || {}
    comp = report["compiler"] || {}
    env = report["environment"] || {}
    stages = report["stages"] || {}
    commands = Array(report["commands"])
    skipped_list = Array(report["unsupported_or_skipped"])

    missing_evidence = []
    missing_evidence << "missing subject.gem" if subj["gem"].to_s.strip.empty?
    missing_evidence << "missing subject.version" if subj["version"].to_s.strip.empty?
    missing_evidence << "missing or invalid subject.source_digest" unless subj["source_digest"].to_s.match?(SHA256_RE)
    missing_evidence << "missing subject.entry_point" if subj["entry_point"].to_s.strip.empty?

    missing_evidence << "missing compiler.repository" if normalize_repo(comp["repository"]).nil?
    missing_evidence << "missing full 40-char compiler.revision" unless comp["revision"].to_s.match?(FULL_SHA_RE)
    Array(comp["provenance_notes"]).each do |note|
      missing_evidence << "compiler provenance: #{note}"
    end

    missing_evidence << "missing environment.target" if env["target"].to_s.strip.empty?
    missing_evidence << "missing environment.platform" if env["platform"].to_s.strip.empty?
    missing_evidence << "missing environment.adapter" if env["adapter"].to_s.strip.empty?
    missing_evidence << "no commands recorded" if commands.empty?

    failed_stages = []
    failed_checks = []
    incomplete_stages = []
    unsupported_stages = []

    STAGE_NAMES.each do |stage_name|
      st = stages[stage_name]
      unless st.is_a?(Hash)
        incomplete_stages << "#{stage_name}:missing"
        next
      end

      status = st["status"].to_s
      checks = Array(st["checks"])

      unless VALID_STAGE_STATUSES.include?(status)
        incomplete_stages << "#{stage_name}:invalid_status(#{status})"
        next
      end

      failing_here = checks.select { |c| c["status"] == "fail" }
      if status == "fail" || !failing_here.empty?
        failed_stages << stage_name
        failing_here.each { |c| failed_checks << "#{stage_name}/#{c["name"]}: #{c["detail"] || "failed"}" }
        failed_checks << "#{stage_name}: stage marked fail" if failing_here.empty?
      elsif status == "unsupported"
        unsupported_stages << stage_name
      elsif status == "pass"
        if checks.empty?
          # Never infer a pass when a stage claims pass without any recorded check evidence.
          incomplete_stages << "#{stage_name}:pass_without_checks"
        elsif checks.any? { |c| c["status"] != "pass" }
          bad = checks.reject { |c| c["status"] == "pass" }.map { |c| "#{c["name"]}=#{c["status"]}" }
          incomplete_stages << "#{stage_name}:non_passing_checks(#{bad.join(", ")})"
        end
      else
        incomplete_stages << "#{stage_name}:#{status}"
      end
    end

    status = if !failed_stages.empty?
               "failed"
             elsif !unsupported_stages.empty?
               "unsupported"
             elsif !incomplete_stages.empty? || !missing_evidence.empty?
               "incomplete"
             else
               "verified"
             end

    reasons = []
    reasons.concat(failed_checks)
    reasons.concat(unsupported_stages.map { |s| "unsupported stage: #{s}" })
    reasons.concat(incomplete_stages.map { |s| "incomplete stage: #{s}" })
    reasons.concat(missing_evidence)

    claim_valid = (status == "verified")
    stage_summary = STAGE_NAMES.map { |s| "#{s}=#{stages.dig(s, "status") || "missing"}" }.join(" ")
    summary = if claim_valid
                extra = skipped_list.empty? ? "" : " (#{skipped_list.size} optional/scope item(s) skipped)"
                "#{stage_summary}#{extra}"
              else
                "#{stage_summary} -> #{status}: #{reasons.first(3).join("; ")}"
              end

    {
      "status" => status,
      "claim_valid" => claim_valid,
      "claim_key" => claim_key_for(report),
      "failed_stages" => failed_stages,
      "reasons" => reasons,
      "summary" => summary
    }
  end

  def finalize_report(report)
    out = report.dup
    out["schema_version"] = SCHEMA_VERSION
    out["generated_at"] ||= Time.now.utc.iso8601
    out["outcome"] = evaluate(out)
    out
  end

  # Validate a previously recorded report (or array of reports from a JSONL ledger)
  # against the current target environment/compiler. Changing compiler repo or rev
  # (or source digest, target, platform, adapter) invalidates any previous claim.
  def check_claim(reports, expected:)
    list = reports.is_a?(Array) ? reports : [reports]
    if list.empty?
      return {
        "valid" => false,
        "status" => "missing",
        "reasons" => ["no compatibility reports found"]
      }
    end

    exp_repo = normalize_repo(expected[:compiler_repository])
    exp_rev = expected[:compiler_revision]
    exp_gem = expected[:gem]
    exp_ver = expected[:version]
    exp_digest = expected[:source_digest]
    exp_target = expected[:target]
    exp_platform = expected[:platform]
    exp_adapter = expected[:adapter]

    # Filter to candidate reports for the same gem (if specified)
    candidates = exp_gem ? list.select { |r| r.dig("subject", "gem") == exp_gem } : list
    if candidates.empty?
      return {
        "valid" => false,
        "status" => "missing",
        "reasons" => ["no reports recorded for gem #{exp_gem.inspect}"]
      }
    end

    # Look for an exact match on all dimensions; latest entry wins (so a newer failure
    # supersedes an older verified entry for the same exact claim key).
    exact_matches = candidates.select do |r|
      mismatches(r,
        gem: exp_gem, version: exp_ver, source_digest: exp_digest,
        compiler_repository: exp_repo, compiler_revision: exp_rev,
        target: exp_target, platform: exp_platform, adapter: exp_adapter).empty?
    end

    unless exact_matches.empty?
      latest = exact_matches.last
      eval_outcome = evaluate(latest)
      if eval_outcome["claim_valid"]
        return {
          "valid" => true,
          "status" => "valid",
          "claim_key" => eval_outcome["claim_key"],
          "reasons" => [],
          "matched_generated_at" => latest["generated_at"]
        }
      else
        return {
          "valid" => false,
          "status" => eval_outcome["status"],
          "claim_key" => eval_outcome["claim_key"],
          "reasons" => eval_outcome["reasons"],
          "matched_generated_at" => latest["generated_at"]
        }
      end
    end

    # No exact match: explain why the most recent prior report is invalidated.
    prior = candidates.last
    reasons = mismatches(prior,
      gem: exp_gem, version: exp_ver, source_digest: exp_digest,
      compiler_repository: exp_repo, compiler_revision: exp_rev,
      target: exp_target, platform: exp_platform, adapter: exp_adapter)
    prior_eval = evaluate(prior)
    reasons << "prior_claim_not_verified: #{prior_eval["status"]}" unless prior_eval["claim_valid"]

    {
      "valid" => false,
      "status" => "invalidated",
      "reasons" => reasons,
      "prior_claim_key" => prior_eval["claim_key"],
      "prior_compiler" => {
        "repository" => prior.dig("compiler", "repository"),
        "revision" => prior.dig("compiler", "revision")
      }
    }
  end

  def mismatches(report, gem:, version:, source_digest:, compiler_repository:, compiler_revision:, target:, platform:, adapter:)
    reasons = []
    reasons << "gem_changed: prior=#{report.dig("subject", "gem").inspect} current=#{gem.inspect}" if gem && report.dig("subject", "gem") != gem
    if version && report.dig("subject", "version") != version
      reasons << "version_changed: prior=#{report.dig("subject", "version").inspect} current=#{version.inspect}"
    end
    if source_digest && report.dig("subject", "source_digest") != source_digest
      reasons << "source_digest_changed: prior=#{report.dig("subject", "source_digest").inspect} current=#{source_digest.inspect}"
    end
    if compiler_repository && normalize_repo(report.dig("compiler", "repository")) != normalize_repo(compiler_repository)
      reasons << "compiler_repository_changed: prior=#{report.dig("compiler", "repository").inspect} current=#{compiler_repository.inspect}"
    end
    if compiler_revision && report.dig("compiler", "revision") != compiler_revision
      reasons << "compiler_revision_changed: prior=#{report.dig("compiler", "revision").inspect} current=#{compiler_revision.inspect}"
    end
    if target && report.dig("environment", "target") != target
      reasons << "target_changed: prior=#{report.dig("environment", "target").inspect} current=#{target.inspect}"
    end
    if platform && report.dig("environment", "platform") != platform
      reasons << "platform_changed: prior=#{report.dig("environment", "platform").inspect} current=#{platform.inspect}"
    end
    if adapter && report.dig("environment", "adapter") != adapter
      reasons << "adapter_changed: prior=#{report.dig("environment", "adapter").inspect} current=#{adapter.inspect}"
    end
    reasons
  end

  def load_reports(path)
    raw = File.read(path).strip
    return [] if raw.empty?

    if raw.start_with?("{") && raw.end_with?("}")
      begin
        parsed = JSON.parse(raw)
        return [parsed]
      rescue JSON::ParserError
        # Fall through to JSONL
      end
    end

    raw.lines.filter_map do |line|
      line = line.strip
      next if line.empty?

      JSON.parse(line)
    end
  end

  # Consume an existing Road `bin/probe` JSON report (either `--ruby-only` or full native).
  def from_road_probe(probe_hash, gem_name: "spin-road", version: nil, source_digest: nil,
                      compiler_repo: nil, compiler_rev: nil, adapter: "sqlite-ffi",
                      entry_point: "bin/probe", commands: nil)
    mode = probe_hash["mode"] || (probe_hash["spinel"] ? "native" : "ruby-only")
    checks_map = probe_hash["checks"] || {}

    compile_checks = []
    load_checks = []
    behavior_checks = []
    skipped = []

    checks_map.each do |name, entry|
      st = entry["status"].to_s
      diag = entry["diagnostic"] || entry["error"] || st
      if name == "meta/version"
        load_checks << { "name" => name, "status" => (st == "pass" ? "pass" : "fail"), "detail" => diag }
      elsif st == "skipped" || st == "unsupported"
        skipped << { "name" => name, "stage" => "behavior", "category" => st, "reason" => diag }
      elsif mode == "ruby-only"
        behavior_checks << { "name" => "cruby:#{name}", "status" => (st == "pass" ? "pass" : "fail"), "detail" => diag }
      else
        # Native probe runs both compile + CRuby/native parity per fixture
        if st == "pass"
          compile_checks << { "name" => "compile:#{name}", "status" => "pass", "detail" => "compiled cleanly" }
          load_checks << { "name" => "load:#{name}", "status" => "pass", "detail" => "executed native fixture" }
          behavior_checks << { "name" => "parity:#{name}", "status" => "pass", "detail" => diag }
        elsif diag.to_s.match?(/compile|refus|syntax|build/i)
          compile_checks << { "name" => "compile:#{name}", "status" => "fail", "detail" => diag }
        else
          compile_checks << { "name" => "compile:#{name}", "status" => "pass", "detail" => "compiled" }
          behavior_checks << { "name" => "parity:#{name}", "status" => "fail", "detail" => diag }
        end
      end
    end

    if mode == "ruby-only"
      skipped << {
        "name" => "native-compilation",
        "stage" => "compile",
        "category" => "skipped",
        "reason" => "road bin/probe ran with --ruby-only; native compile and parity were not executed"
      }
    end

    inferred_ver = version || checks_map.dig("meta/version", "diagnostic").to_s[/Road::VERSION (\S+)/, 1]
    rev = compiler_rev || probe_hash["spinel"]

    report = {
      "subject" => {
        "gem" => gem_name,
        "version" => inferred_ver,
        "source_digest" => source_digest,
        "entry_point" => entry_point
      },
      "compiler" => {
        "name" => mode == "ruby-only" ? "cruby" : "spinel",
        "repository" => normalize_repo(compiler_repo),
        "revision" => rev,
        "version_string" => probe_hash["compiler"],
        "cruby_version" => probe_hash["ruby"],
        "provenance_notes" => []
      },
      "environment" => {
        "target" => mode == "ruby-only" ? "cruby-only" : "native",
        "platform" => probe_hash["platform"] || platform_id,
        "adapter" => adapter
      },
      "commands" => commands || [
        {
          "label" => "road bin/probe (#{mode})",
          "stage" => mode == "ruby-only" ? "behavior" : "compile",
          "argv" => mode == "ruby-only" ? ["bin/probe", "--ruby-only"] : ["bin/probe"],
          "exit_status" => checks_map.values.all? { |v| v["status"] == "pass" } ? 0 : 1
        }
      ],
      "stages" => {
        "compile" => mode == "ruby-only" ? empty_stage("skipped") : build_stage(checks: compile_checks),
        "load" => build_stage(checks: load_checks),
        "behavior" => build_stage(checks: behavior_checks)
      },
      "unsupported_or_skipped" => skipped
    }

    finalize_report(report)
  end

  def format_table(reports)
    lines = []
    lines << "| Gem | Version | Compiler | Target / Platform | Adapter | Compile | Load | Behavior | Skipped / Unsupported | Outcome |"
    lines << "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
    reports.each do |r|
      ev = evaluate(r)
      subj = r["subject"] || {}
      comp = r["compiler"] || {}
      env = r["environment"] || {}
      stages = r["stages"] || {}
      companions = Array(subj["companions"])
      gem_col = if companions.empty?
                  "`#{subj["gem"]}`"
                else
                  ([subj["gem"]] + companions.map { |c| c["gem"] }).map { |g| "`#{g}`" }.join(" + ")
                end
      ver_col = if companions.empty?
                  "`#{subj["version"]}`"
                else
                  ([subj["version"]] + companions.map { |c| c["version"] }).map { |v| "`#{v}`" }.join(" + ")
                end
      repo_short = comp["repository"].to_s.sub(%r{\Ahttps?://github\.com/}, "")
      rev_short = comp["revision"] ? comp["revision"][0, 10] : "missing"
      compiler_col = repo_short.empty? ? "`unknown@#{rev_short}`" : "`#{repo_short}@#{rev_short}`"
      target_col = "`#{env["target"]}` / `#{env["platform"]}`"
      adapter_col = "`#{env["adapter"]}`"
      c_st = stages.dig("compile", "status") || "missing"
      l_st = stages.dig("load", "status") || "missing"
      b_st = stages.dig("behavior", "status") || "missing"
      skipped = Array(r["unsupported_or_skipped"])
      skip_col = skipped.empty? ? "none" : skipped.map { |s| "#{s["name"]} (#{s["category"]})" }.join("; ")
      lines << "| #{gem_col} | #{ver_col} | #{compiler_col} | #{target_col} | #{adapter_col} | #{c_st} | #{l_st} | #{b_st} | #{skip_col} | **#{ev["status"]}** |"
    end
    lines.join("\n") + "\n"
  end

  # Run an isolated verification of an installed spin-road + spin-off .gem pair,
  # emitting a full machine-readable compatibility report separating compile, load,
  # behavior, and unsupported/skipped cases.
  def run_installed_pair(road_gem:, spinoff_gem:, spinel_root:, compiler_repo: nil,
                         compiler_rev: nil, adapter: "sqlite-ffi", break_behavior: false,
                         examples_dir: nil)
    road_gem = File.expand_path(road_gem)
    spinoff_gem = File.expand_path(spinoff_gem)
    spinel_root = File.expand_path(spinel_root)
    spinel_bin = File.join(spinel_root, "bin", "spinel")
    raise ArgumentError, "Missing spinel binary at #{spinel_bin}" unless File.executable?(spinel_bin)

    road_digests = digest_gem_archive(road_gem)
    spinoff_digests = digest_gem_archive(spinoff_gem)

    road_ver = gem_spec_field(road_gem, "version")
    spinoff_ver = gem_spec_field(spinoff_gem, "version")

    compiler = resolve_compiler(
      spinel_bin:,
      spinel_root:,
      compiler_repo:,
      compiler_rev:
    )

    commands = []
    compile_checks = []
    load_checks = []
    behavior_checks = []
    skipped = [
      {
        "name" => "adapter:sqlite-bundled",
        "stage" => "behavior",
        "category" => "skipped",
        "reason" => "run targeted #{adapter} adapter only"
      },
      {
        "name" => "adapter:postgresql",
        "stage" => "behavior",
        "category" => "skipped",
        "reason" => "PostgreSQL adapter not exercised in SQLite pair check"
      }
    ]

    record_cmd = lambda do |label, stage, argv, chdir:, env: {}|
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      out, err, status = Open3.capture3(env, *argv, chdir:)
      ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round
      commands << {
        "label" => label,
        "stage" => stage,
        "argv" => argv,
        "exit_status" => status.exitstatus,
        "duration_ms" => ms
      }
      [out, err, status]
    end

    Dir.mktmpdir("compat-installed-pair-") do |work|
      work = File.realpath(work)
      gem_home = File.join(work, "gems")
      FileUtils.mkdir_p(gem_home)
      sys_gem_path = `gem env gempath`.strip
      iso_env = {
        "GEM_HOME" => gem_home,
        "GEM_PATH" => [gem_home, sys_gem_path].reject(&:empty?).join(File::PATH_SEPARATOR),
        "BUNDLE_GEMFILE" => nil,
        "BUNDLE_PATH" => nil,
        "BUNDLE_APP_CONFIG" => nil,
        "RUBYOPT" => nil,
        "RUBYLIB" => nil,
        "LANG" => "en_US.UTF-8"
      }

      _out, err, st = record_cmd.call(
        "isolated gem install spin-road + spin-off",
        "load",
        ["gem", "install", "--local", "--no-document", "--ignore-dependencies", road_gem, spinoff_gem],
        chdir: work,
        env: iso_env
      )
      if st.success?
        load_checks << { "name" => "gem-install", "status" => "pass",
"detail" => "installed spin-road #{road_ver} and spin-off #{spinoff_ver} into scratch GEM_HOME" }

        # Build isolated app bundle
        app_dir = File.join(work, "app")
        FileUtils.mkdir_p(app_dir)
        File.write(
          File.join(app_dir, "Gemfile"),
          <<~RUBY
            source "https://rubygems.org"
            gem "spin-road", "= #{road_ver}"
            gem "spin-off", "= #{spinoff_ver}"
            gem "rack", "~> 3.2"
            gem "sqlite3", ">= 2.0"
            gem "puma"
          RUBY
        )
        bundle_env = iso_env.merge(
          "BUNDLE_GEMFILE" => File.join(app_dir, "Gemfile"),
          "BUNDLE_APP_CONFIG" => File.join(app_dir, ".bundle"),
          "BUNDLE_PATH__SYSTEM" => "true"
        )
        _bout, berr, bst = record_cmd.call(
          "bundle install --local",
          "load",
          ["bundle", "install", "--local", "--quiet"],
          chdir: app_dir,
          env: bundle_env
        )
        load_checks << if bst.success?
                         { "name" => "bundle-install", "status" => "pass", "detail" => "resolved installed spin-road + spin-off offline" }
                       else
                         { "name" => "bundle-install", "status" => "fail", "detail" => berr.lines.first(3).join.strip }
                       end

        if bst.success?
          # Load check: Bundler.require and canonical require load each gem once from scratch GEM_HOME
          load_probe = <<~RUBY
            require "bundler/setup"
            Bundler.require(:default)
            again_road = require "road"
            again_spinoff = require "spinoff"
            require "road/sqlite"
            road_path = $LOADED_FEATURES.grep(%r{/road\\.rb\\z}).first.to_s
            spinoff_path = $LOADED_FEATURES.grep(%r{/spinoff\\.rb\\z}).first.to_s
            abort "road not from scratch GEM_HOME: \#{road_path}" unless road_path.start_with?(ENV["GEM_HOME"] + "/")
            abort "spinoff not from scratch GEM_HOME: \#{spinoff_path}" unless spinoff_path.start_with?(ENV["GEM_HOME"] + "/")
            abort "road loaded twice" if again_road
            abort "spinoff loaded twice" if again_spinoff
            puts "road=\#{Road::VERSION} spinoff=\#{Spinoff::VERSION}"
          RUBY
          lout, lerr, lst = record_cmd.call(
            "Bundler.require + canonical require single-init",
            "load",
            ["bundle", "exec", "ruby", "-e", load_probe],
            chdir: app_dir,
            env: bundle_env
          )
          load_checks << if lst.success? && lout.strip == "road=#{road_ver} spinoff=#{spinoff_ver}"
                           { "name" => "cruby-pair-load", "status" => "pass", "detail" => lout.strip }
                         else
                           { "name" => "cruby-pair-load", "status" => "fail", "detail" => (lerr.empty? ? lout : lerr).strip }
                         end

          # Write minimal Road + Spinoff pair app (mirrors Road's examples/installed)
          write_pair_app(app_dir, examples_dir:, break_behavior:)

          # Compile stage: road-build server.rb -o build/app
          compile_env = bundle_env.merge("SPINEL_ROOT" => spinel_root)
          cout, cerr, cst = record_cmd.call(
            "road-build server.rb -o build/app",
            "compile",
            ["bundle", "exec", "road-build", "server.rb", "-o", "build/app"],
            chdir: app_dir,
            env: compile_env
          )
          build_log = "#{cout}\n#{cerr}"
          has_refusal = build_log.match?(/refus/i)
          if cst.success? && !has_refusal && File.executable?(File.join(app_dir, "build/app"))
            compile_checks << { "name" => "road-build", "status" => "pass", "detail" => "compiled build/app with zero refusals" }
          else
            detail = has_refusal ? "native build reported refusals" : cerr.lines.last(4).join.strip
            compile_checks << { "name" => "road-build", "status" => "fail", "detail" => detail }
          end

          # Native load check: native binary executes migrate cleanly
          if cst.success? && !has_refusal
            mout, merr, mst = record_cmd.call(
              "native build/app migrate",
              "load",
              [File.join(app_dir, "build/app"), "migrate"],
              chdir: app_dir,
              env: iso_env.merge("NOTES_DB" => "native.sqlite3")
            )
            load_checks << if mst.success? && mout.include?("schema version 1")
                             { "name" => "native-binary-load", "status" => "pass", "detail" => mout.strip }
                           else
                             { "name" => "native-binary-load", "status" => "fail", "detail" => (merr.empty? ? mout : merr).strip }
                           end

            # Behavior stage: compare CRuby Rack/Puma vs native build/app across CRUD + errors + restart
            cruby_mig_out, cruby_mig_err, cruby_mig_st = record_cmd.call(
              "CRuby server.rb migrate",
              "behavior",
              ["bundle", "exec", "ruby", "server.rb", "migrate"],
              chdir: app_dir,
              env: bundle_env.merge("NOTES_DB" => "rack.sqlite3")
            )
            if cruby_mig_st.success?
              rack_transcript = cruby_mig_out + run_http_pair_suite(
                app_dir:,
                env: bundle_env.merge("NOTES_DB" => "rack.sqlite3"),
                start_cmd: ->(port) { ["bundle", "exec", "puma", "-q", "-t", "1:1", "-w", "0", "-b", "tcp://127.0.0.1:#{port}", "config.ru"] },
                log_path: File.join(work, "puma.log")
              )
              native_transcript = mout.gsub("native.sqlite3", "rack.sqlite3") + run_http_pair_suite(
                app_dir:,
                env: iso_env.merge("NOTES_DB" => "native.sqlite3"),
                start_cmd: ->(_port) { [File.join(app_dir, "build/app"), "serve"] },
                port_env: true,
                log_path: File.join(work, "native.log")
              )
              commands << {
                "label" => "HTTP CRUD + Unicode + restart parity suite (Rack vs native)",
                "stage" => "behavior",
                "argv" => %w[http-pair-suite rack native],
                "exit_status" => (rack_transcript == native_transcript ? 0 : 1)
              }

              expected_transcript = <<~TXT
                notes: rack.sqlite3 at schema version 1
                201 POST /notes {"id":1,"title":"First"}
                201 POST /notes {"id":2,"title":"Zweite – ünïcode"}
                409 POST /notes {"error":"duplicate","title":"First"}
                422 POST /notes {"error":"title is required"}
                200 GET /notes/1 {"id":1,"title":"First"}
                200 GET /notes/2/raw {"id":2,"title":"Zweite – ünïcode"}
                404 GET /notes/99 {"error":"not_found"}
                404 GET /nowhere {"error":"not_found"}
                -- restart
                200 GET /notes/2 {"id":2,"title":"Zweite – ünïcode"}
                200 GET /notes/1/raw {"id":1,"title":"First"}
                201 POST /notes {"id":3,"title":"Third"}
              TXT

              if rack_transcript == native_transcript && rack_transcript == expected_transcript
                behavior_checks << {
                  "name" => "http-crud-restart-parity",
                  "status" => "pass",
                  "detail" => "Rack and native transcripts identical (#{rack_transcript.lines.size} lines) and match expected fixture"
                }
              else
                diff_line = first_diff_line(expected_transcript, native_transcript)
                diff_pair = first_diff_line(rack_transcript, native_transcript)
                detail = if rack_transcript == native_transcript
                           "fixture mismatch: #{diff_line}"
                         else
                           "Rack vs native mismatch: #{diff_pair}"
                         end
                behavior_checks << {
                  "name" => "http-crud-restart-parity",
                  "status" => "fail",
                  "detail" => detail
                }
              end
            else
              behavior_checks << { "name" => "cruby-migrate", "status" => "fail", "detail" => cruby_mig_err.strip }
            end
          end
        end
      else
        load_checks << { "name" => "gem-install", "status" => "fail", "detail" => err.lines.first(3).join.strip }
      end
    end

    report = {
      "subject" => {
        "gem" => "spin-road",
        "version" => road_ver,
        "source_digest" => road_digests["source_digest"],
        "artifact_digest" => road_digests["artifact_digest"],
        "entry_point" => "server.rb",
        "entry_points" => %w[road road/sqlite spinoff server.rb],
        "companions" => [
          {
            "gem" => "spin-off",
            "version" => spinoff_ver,
            "source_digest" => spinoff_digests["source_digest"],
            "artifact_digest" => spinoff_digests["artifact_digest"],
            "entry_point" => "lib/spinoff.rb"
          }
        ]
      },
      "compiler" => compiler,
      "environment" => {
        "target" => "native",
        "platform" => platform_id,
        "uname" => uname_string,
        "adapter" => adapter
      },
      "commands" => commands,
      "stages" => {
        "compile" => build_stage(checks: compile_checks),
        "load" => build_stage(checks: load_checks),
        "behavior" => build_stage(checks: behavior_checks)
      },
      "unsupported_or_skipped" => skipped
    }

    finalize_report(report)
  end

  def gem_spec_field(gem_path, field)
    out, err, st = Open3.capture3("gem", "spec", gem_path, field)
    raise "Failed to read #{field} from #{gem_path}: #{err}" unless st.success?

    out[/^#{Regexp.escape(field)}:\s*(.+)$/, 1]&.strip&.delete_prefix('"')&.delete_suffix('"')
  end

  def first_diff_line(a, b)
    al = a.lines
    bl = b.lines
    max = [al.size, bl.size].max
    max.times do |i|
      return "L#{i + 1} expected=#{al[i].inspect} actual=#{bl[i].inspect}" if al[i] != bl[i]
    end
    "identical"
  end

  def write_pair_app(app_dir, examples_dir: nil, break_behavior: false)
    if examples_dir && File.exist?(File.join(examples_dir, "app.rb"))
      %w[app.rb server.rb config.ru].each do |f|
        FileUtils.cp(File.join(examples_dir, f), File.join(app_dir, f))
      end
    else
      File.write(File.join(app_dir, "app.rb"), <<~RUBY)
        # frozen_string_literal: true
        require "road"
        require "road/sqlite"
        require "spinoff"

        Spinoff.migration(1) do |schema|
          schema.create_table(:notes) do |t|
            t.primary_key :id
            t.string :title, null: false
            t.index :title, unique: true
          end
        end

        module Notes
          @db = nil

          def self.path = ENV.fetch("NOTES_DB", "notes.sqlite3")

          def self.db
            @db ||= Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 2000, foreign_keys: true)
          end

          def self.migrate = Spinoff::Migrator.run(db, Spinoff.migrations)

          def self.raw_title(id)
            conn = Road::SQLite.new(path)
            st = conn.prepare("SELECT title FROM notes WHERE id = ?")
            st.reset
            st.bind_int(1, id)
            title = st.step ? st.text(0) : nil
            st.reset
            st.close
            conn.close
            title
          end
        end

        class NotesApp < Road
          on "/notes" do
            post "" do
              title = json_body["title"].to_s.strip
              halt 422, {error: "title is required"} if title.empty?
              begin
                id = Notes.db[:notes].insert(title: title)
              rescue Spinoff::UniqueConstraintViolation
                halt 409, {error: "duplicate", title: title}
              end
              status 201
              {id: id, title: title}
            end

            get "/:id(int)" do |id|
              row = Notes.db[:notes].where(id: id).first
              halt 404, {error: "not_found"} if row.nil?
              {id: row["id"], title: row["title"]}
            end

            get "/:id(int)/raw" do |id|
              title = Notes.raw_title(id)
              halt 404, {error: "not_found"} if title.nil?
              {id: id, title: title}
            end
          end

          not_found { {error: "not_found"} }
        end
      RUBY
      File.write(File.join(app_dir, "server.rb"), <<~'RUBY')
        # frozen_string_literal: true
        require_relative "app"
        require "road/server"

        case ARGV.empty? ? "serve" : ARGV[0]
        when "migrate"
          puts "notes: #{Notes.path} at schema version #{Notes.migrate}"
        when "serve"
          Road::Server.from_env(NotesApp.handler).run
        else
          $stderr.puts "usage: app [migrate|serve]"
          exit 2
        end
      RUBY
      File.write(File.join(app_dir, "config.ru"), <<~RUBY)
        # frozen_string_literal: true
        require_relative "app"
        run NotesApp
      RUBY
    end

    return unless break_behavior

    # Deliberate behavioral defect that compiles cleanly on both runtimes
    # (or diverges between native and expected fixture after successful compilation).
    app_path = File.join(app_dir, "app.rb")
    src = File.read(app_path)
    mutated = src.sub('"not_found"', '"missing_record_injected_defect"')
    raise "Could not inject behavioral defect into #{app_path}" if mutated == src

    File.write(app_path, mutated)
  end

  def run_http_pair_suite(app_dir:, env:, start_cmd:, log_path:, port_env: false)
    require "socket"
    require "net/http"

    run_once = lambda do |requests|
      srv = TCPServer.new("127.0.0.1", 0)
      port = srv.addr[1]
      srv.close
      run_env = port_env ? env.merge("PORT" => port.to_s, "WORKERS" => "1") : env
      pid = Process.spawn(run_env, *start_cmd.call(port), chdir: app_dir, %i[out err] => [log_path, "a"])
      begin
        ready = false
        100.times do
          TCPSocket.new("127.0.0.1", port).close
          ready = true
          break
        rescue Errno::ECONNREFUSED, Errno::EHOSTUNREACH
          sleep 0.05
        end
        raise "Server failed to start on port #{port}; log:\n#{File.read(log_path)}" unless ready

        out = +""
        requests.each do |meth, path, body|
          http = Net::HTTP.new("127.0.0.1", port)
          req = meth == "POST" ? Net::HTTP::Post.new(path) : Net::HTTP::Get.new(path)
          if body
            req["Content-Type"] = "application/json"
            req.body = body
          end
          res = http.request(req)
          out << "#{res.code} #{meth} #{path} #{res.body.force_encoding("UTF-8")}\n"
        end
        out
      ensure
        begin
          Process.kill("TERM", pid)
        rescue StandardError
          nil
        end
        begin
          Process.wait(pid)
        rescue StandardError
          nil
        end
      end
    end

    first_batch = [
      ["POST", "/notes", '{"title":"First"}'],
      ["POST", "/notes", '{"title":"Zweite – ünïcode"}'],
      ["POST", "/notes", '{"title":"First"}'],
      ["POST", "/notes", '{"title":"  "}'],
      ["GET", "/notes/1", nil],
      ["GET", "/notes/2/raw", nil],
      ["GET", "/notes/99", nil],
      ["GET", "/nowhere", nil]
    ]
    second_batch = [
      ["GET", "/notes/2", nil],
      ["GET", "/notes/1/raw", nil],
      ["POST", "/notes", '{"title":"Third"}']
    ]

    run_once.call(first_batch) + "-- restart\n" + run_once.call(second_batch)
  end

  def run_cli(argv)
    args = argv.dup
    cmd = args.shift
    case cmd
    when "validate"
      path = args.shift or abort "usage: compat-report validate REPORT.json"
      reports = CompatReport.load_reports(path)
      abort "no reports in #{path}" if reports.empty?
      all_ok = true
      reports.each do |r|
        ev = CompatReport.evaluate(r)
        puts JSON.pretty_generate(ev)
        all_ok = false unless ev["claim_valid"]
      end
      exit(all_ok ? 0 : 1)

    when "check"
      path = args.shift or abort "usage: compat-report check REPORT_OR_LEDGER [options]"
      opts = {}
      OptionParser.new do |o|
        o.on("--gem NAME") { |v| opts[:gem] = v }
        o.on("--version VER") { |v| opts[:version] = v }
        o.on("--source-digest DIGEST") { |v| opts[:source_digest] = v }
        o.on("--compiler-repo URL") { |v| opts[:compiler_repository] = v }
        o.on("--compiler-rev SHA") { |v| opts[:compiler_revision] = v }
        o.on("--target TARGET") { |v| opts[:target] = v }
        o.on("--platform PLAT") { |v| opts[:platform] = v }
        o.on("--adapter ADAPTER") { |v| opts[:adapter] = v }
      end.parse!(args)
      reports = CompatReport.load_reports(path)
      result = CompatReport.check_claim(reports, expected: opts)
      puts JSON.pretty_generate(result)
      exit(result["valid"] ? 0 : 1)

    when "record"
      report_path = args.shift or abort "usage: compat-report record REPORT.json --ledger LEDGER.jsonl"
      ledger_path = nil
      OptionParser.new do |o|
        o.on("--ledger PATH") { |v| ledger_path = v }
      end.parse!(args)
      abort "--ledger PATH is required" unless ledger_path
      report = CompatReport.finalize_report(JSON.parse(File.read(report_path)))
      FileUtils.mkdir_p(File.dirname(ledger_path))
      File.open(ledger_path, "a") { |f| f.write("#{JSON.generate(report)}\n") }
      puts "recorded #{report.dig("subject", "gem")} #{report.dig("subject", "version")} (#{report.dig("outcome", "status")}) -> #{ledger_path}"

    when "consume-road-probe"
      probe_path = args.shift or abort "usage: compat-report consume-road-probe PROBE.json [options]"
      opts = { gem_name: "spin-road", adapter: "sqlite-ffi", entry_point: "bin/probe" }
      out_path = nil
      OptionParser.new do |o|
        o.on("--gem NAME") { |v| opts[:gem_name] = v }
        o.on("--version VER") { |v| opts[:version] = v }
        o.on("--source-digest DIGEST") { |v| opts[:source_digest] = v }
        o.on("--compiler-repo URL") { |v| opts[:compiler_repo] = v }
        o.on("--compiler-rev SHA") { |v| opts[:compiler_rev] = v }
        o.on("--adapter ADAPTER") { |v| opts[:adapter] = v }
        o.on("--out PATH") { |v| out_path = v }
      end.parse!(args)
      probe_hash = JSON.parse(File.read(probe_path))
      report = CompatReport.from_road_probe(probe_hash, **opts)
      json = JSON.pretty_generate(report) + "\n"
      if out_path
        FileUtils.mkdir_p(File.dirname(out_path))
        File.write(out_path, json)
      else
        puts json
      end
      exit(report.dig("outcome", "claim_valid") ? 0 : 1)

    when "run-installed-pair"
      opts = { adapter: "sqlite-ffi", break_behavior: false }
      out_path = nil
      OptionParser.new do |o|
        o.on("--road-gem PATH") { |v| opts[:road_gem] = v }
        o.on("--spinoff-gem PATH") { |v| opts[:spinoff_gem] = v }
        o.on("--spinel-root DIR") { |v| opts[:spinel_root] = v }
        o.on("--compiler-repo URL") { |v| opts[:compiler_repo] = v }
        o.on("--compiler-rev SHA") { |v| opts[:compiler_rev] = v }
        o.on("--adapter ADAPTER") { |v| opts[:adapter] = v }
        o.on("--examples-dir DIR") { |v| opts[:examples_dir] = v }
        o.on("--break-behavior") { opts[:break_behavior] = true }
        o.on("--out PATH") { |v| out_path = v }
      end.parse!(args)
      %i[road_gem spinoff_gem spinel_root].each do |req|
        abort "missing required option --#{req.to_s.tr("_", "-")}" unless opts[req]
      end
      report = CompatReport.run_installed_pair(**opts)
      json = JSON.pretty_generate(report) + "\n"
      if out_path
        FileUtils.mkdir_p(File.dirname(out_path))
        File.write(out_path, json)
      else
        puts json
      end
      warn "installed-pair outcome: #{report.dig("outcome", "status")} — #{report.dig("outcome", "summary")}"
      exit(report.dig("outcome", "claim_valid") ? 0 : 1)

    when "table"
      abort "usage: compat-report table REPORT1.json [REPORT2.json ...]" if args.empty?
      reports = args.flat_map { |p| CompatReport.load_reports(p) }
      puts CompatReport.format_table(reports)

    else
      warn <<~USAGE
        Usage: bin/compat-report <command> [args]

          validate REPORT.json                     Re-evaluate report; exit 0 only on valid verified claim
          check REPORT_OR_LEDGER [options]         Verify claim against current compiler/source/env; fail if invalidated
          record REPORT.json --ledger LEDGER.jsonl Append report to an append-only JSONL ledger
          consume-road-probe PROBE.json [options]  Convert Road bin/probe JSON into canonical report schema
          run-installed-pair [options]             Verify installed spin-road + spin-off .gem pair and emit report
          table FILE [FILE ...]                    Render human-readable Markdown support table from report(s)
      USAGE
      exit(cmd.nil? || cmd == "-h" || cmd == "--help" ? 0 : 1)
    end
  end
end
