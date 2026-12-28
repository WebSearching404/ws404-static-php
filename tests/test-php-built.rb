require "digest"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "yaml"

root = File.expand_path("..", __dir__)
jobs = YAML.load_file("#{root}/.github/workflows/build.yml").fetch("jobs")
package = jobs.fetch("build").fetch("steps").find { |s| s["name"] == "Package" }.fetch("run")
publish = jobs.fetch("publish").fetch("steps").find { |s| s["name"] == "Publish" }.fetch("run")
# Distinct patches expose a release that accidentally reuses one probe for every minor.
versions = {"8.1" => "8.1.23", "8.3" => "8.3.19", "8.4" => "8.4.12", "8.6" => "8.6.7"}
minors = versions.keys
legacy = minors - ["8.6"]
Dir.mktmpdir do |dir|
  build = "#{dir}/build"
  release = "#{dir}/release"
  FileUtils.mkdir_p("#{build}/buildroot/bin")
  FileUtils.mkdir_p("#{release}/dist")
  FileUtils.cp_r("#{root}/scripts", build)
  FileUtils.mkdir_p("#{release}/scripts")
  FileUtils.cp(%w[php-built-lines.py php_matrix.py].map { |f| "#{root}/scripts/#{f}" }, "#{release}/scripts/")
  File.write("#{release}/scripts/publish-release.sh", <<~'SH')
    #!/bin/bash
    while [[ $# -gt 0 ]]; do
      if [[ "$1" == --notes-file ]]; then cp -- "$2" "$CAPTURE"; exit; fi
      shift
    done
    exit 1
  SH
  File.write("#{build}/buildroot/bin/php", <<~'SH')
    #!/bin/sh
    case "$1" in
      -v) echo "PHP $PROBE_VERSION (cli)" ;;
      -r) [ "${PROBE_FAIL:-0}" = 0 ] || exit 5; printf '%s' "$PROBE_VERSION" ;;
      *) exit 1 ;;
    esac
  SH
  File.chmod(0755, "#{build}/buildroot/bin/php")
  output = "#{dir}/outputs"
  env = { "GITHUB_OUTPUT" => output, "GITHUB_WORKSPACE" => release, "RUNNER_TEMP" => dir,
          "CAPTURE" => "#{dir}/notes", "REPO" => "example/project", "RELEASE_TAG" => "v-test",
          "SPC_REF_INPUT" => "" }
  failing = env.merge("PHP_VERSION" => "8.3", "PROBE_VERSION" => versions.fetch("8.3"), "PROBE_FAIL" => "1")
  _, status = Open3.capture2e(failing, "bash", "-c", package, chdir: build)
  raise "failed version probe accepted" if status.success?
  versions.each do |minor, version|
    probe = env.merge("PHP_VERSION" => minor, "PROBE_VERSION" => version)
    msg, status = Open3.capture2e(probe, "bash", "-c", package, chdir: build)
    raise "package: #{msg}" unless status.success?
  end
  allowed = {"single" => ["8.3"], "legacy" => legacy, "full" => minors, "reordered" => minors.reverse}
  cases = allowed.keys + ["trial alone", "partial", "override", "missing record", "missing archive",
                          "different bytes", "wrong minor", "ambiguous patch", "unexpected archive", "duplicate minor"]
  cases.each do |name|
    dist = "#{release}/dist"
    FileUtils.rm_rf(dist)
    FileUtils.mkdir_p(dist)
    FileUtils.rm_f(env.fetch("CAPTURE"))
    selected = allowed.fetch(name, minors)
    selected = ["8.6"] if name == "trial alone"
    selected = minors - ["8.1"] if name == "partial"
    selected.each do |minor|
      asset = "php-#{minor}-cli-linux-x86_64.tar.gz"
      FileUtils.cp(["#{build}/#{asset}", "#{build}/#{asset}.version"], dist)
    end
    asset = "#{dist}/php-8.6-cli-linux-x86_64.tar.gz"
    case name
    when "missing record" then FileUtils.rm(asset + ".version")
    when "missing archive" then FileUtils.rm(asset)
    when "different bytes" then File.open(asset, "ab") { |f| f << "." }
    when "wrong minor" then File.write(asset + ".version", File.read(asset + ".version").sub(/8\.6\.7$/, "8.4.7"))
    when "ambiguous patch"
      File.open(asset + ".version", "a") { |f| f.puts "8.6.8" }
      # A bad final record must not emit the three earlier PHP-BUILT lines.
      lines, _, result = Open3.capture3(env, "python3", "#{release}/scripts/php-built-lines.py", JSON.generate(selected), chdir: dist)
      raise "ambiguous patch emitted metadata or succeeded" unless result.exitstatus == 1 && lines.empty?
    when "unexpected archive" then File.write("#{dist}/extra.tar.gz", "extra")
    when "duplicate minor" then selected = selected + ["8.3"]
    end
    inputs = env.merge("PHP_VERSIONS" => JSON.generate(selected))
    inputs["SPC_REF_INPUT"] = "3.0.1" if name == "override"
    msg, status = Open3.capture2e(inputs, "bash", "-c", publish, chdir: release)
    valid = allowed.key?(name)
    raise "#{name}: #{msg}" unless status.success? == valid && File.exist?(env.fetch("CAPTURE")) == valid
    if valid
      records = File.readlines(env.fetch("CAPTURE"), chomp: true).grep(/^PHP-BUILT /)
      raise "#{name}: patch records" unless records == selected.sort.map { |minor| "PHP-BUILT #{minor} #{versions.fetch(minor)}" }
    end
  end
  puts "Read-only packaging and #{cases.length} release metadata cases passed"
end
