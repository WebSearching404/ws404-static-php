require "base64"
require "digest"
require "json"
require "open3"
require "socket"
require "tmpdir"
require "yaml"

root = File.expand_path("..", __dir__)
workflow = YAML.load_file("#{root}/.github/workflows/build.yml")
step = workflow.fetch("jobs").fetch("build").fetch("steps").find { |s| s["id"] == "spc" }
config = step.fetch("env")
raise "missing PHP selection" unless config.fetch("PHP_VERSION") == '${{ matrix.php }}'
raise "missing matrix input" unless config.fetch("PHP_VERSIONS") == '${{ github.event.inputs.php-versions }}'
raise "missing release input" unless config.fetch("RELEASE_TAG") == '${{ github.event.inputs.release-tag }}'
raise "missing builder input" unless config.fetch("SPC_REF_INPUT") == '${{ github.event.inputs.spc-ref }}'
pinned = config.fetch("TESTED_SPC_REF")
trial = config.fetch("PHP86_SPC_REF")
raise "expected a pinned v2 builder" unless pinned.match?(/\A2\.\d+\.\d+\z/)
raise "expected the tested PHP 8.6 builder" unless trial == "3.0.1"
%w[TESTED_SPC_SHA256 PHP86_SPC_SHA256].each do |key|
  raise "expected a SHA-256 for #{key}" unless config.fetch(key).match?(/\A[0-9a-f]{64}\z/)
end

Dir.mktmpdir do |dir|
  # Exercise the actual selection and digest check. Stop at extraction.
  File.write("#{dir}/curl", <<~'SH')
    #!/bin/bash
    printf '%s\n' "${!#}" > "$RUNNER_TEMP/url"
    while [[ "$1" != "-o" ]]; do shift; done
    printf 'fixture' > "$2"
  SH
  File.write("#{dir}/tar", <<~'SH')
    #!/bin/bash
    printf '%s\n' "$SPC_TOOLCHAIN" > "$RUNNER_TEMP/toolchain"
    exit 41
  SH
  File.chmod(0755, "#{dir}/curl", "#{dir}/tar")
  good, bad = Digest::SHA256.hexdigest("fixture"), "0" * 64
  cases = [
    # PHP, builder input, release tag, expected builder, result
    ["8.1", "", "v-test", pinned, :extract],
    ["8.3", pinned, "", pinned, :mismatch],
    ["8.4", "alternate", "", "alternate", :extract],
    ["8.6", "", "", trial, :extract],
    ["8.6", trial, "", trial, :extract],
    ["8.6", "", "", trial, :mismatch],
    ["8.6", trial, "", trial, :mismatch],
    ["8.6", pinned, "", nil, :refuse],
    ["8.6", "", "v-test", nil, :refuse]
  ]
  full = %w[8.1 8.3 8.4 8.6]
  full.each do |php|
    builder = php == "8.6" ? trial : pinned
    cases << [php, "", "", builder, :extract, full]
    cases << [php, "", "v-test", builder, :extract, full]
    cases << [php, "", "v-test", builder, :mismatch, full]
    cases << [php, "alternate", "v-test", nil, :refuse, full]
  end
  cases << ["8.1", "", "v-test", nil, :refuse, %w[8.1 8.6]]
  cases.each do |php, ref, tag, expected, result, versions|
    %w[url output env toolchain].each { |file| File.write("#{dir}/#{file}", "") }
    env = config.merge("RUNNER_TEMP" => dir, "GITHUB_OUTPUT" => "#{dir}/output", "GITHUB_ENV" => "#{dir}/env",
                       "PATH" => "#{dir}:#{ENV.fetch("PATH")}", "PHP_VERSION" => php, "RELEASE_TAG" => tag,
                       "PHP_VERSIONS" => JSON.generate(versions || [php]),
                       "SPC_REF_INPUT" => ref, "SPC_TOOLCHAIN" => workflow.fetch("env").fetch("SPC_TOOLCHAIN"),
                       "TESTED_SPC_SHA256" => expected == pinned && result == :extract ? good : bad,
                       "PHP86_SPC_SHA256" => expected == trial && result == :extract ? good : bad)
    output, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"), chdir: root)
    url = File.read("#{dir}/url").strip
    if result == :refuse
      raise "PHP #{php} must refuse #{ref} #{tag} before download" unless status.exitstatus == 1 && url.empty?
      next
    end
    raise "PHP #{php} selected the wrong builder" unless url.end_with?("/#{expected}/spc-linux-x86_64.tar.gz")
    raise "incorrect verification result for #{expected}: #{output}" unless status.exitstatus == (result == :extract ? 41 : 1)
    next unless result == :extract
    zig = php == "8.6" ? 'StaticPHP\Toolchain\ZigToolchain' : 'SPC\toolchain\ZigToolchain'
    raise "wrong PHP #{php} toolchain at extraction" unless File.read("#{dir}/toolchain").strip == zig
    exports = File.readlines("#{dir}/env", chomp: true).grep(/\ASPC_TOOLCHAIN=/)
    raise "wrong PHP #{php} toolchain for later steps" unless exports == (php == "8.6" ? ["SPC_TOOLCHAIN=#{zig}"] : [])
  end
end

# Use a dummy credential and a loopback server for both names. The redirected
# download must work without receiving the API credential.
helper = "#{root}/scripts/with-github-api-access.sh"
Dir.mktmpdir do |dir|
  env = { "SPC_GITHUB_API_TOKEN" => "fixture-token", "TMPDIR" => dir }
  TCPServer.open("127.0.0.1", 0) do |server|
    port = server.local_address.ip_port
    headers = []
    listener = Thread.new do
      2.times do |i|
        socket = server.accept
        begin
          request = []
          while (line = socket.gets) && line != "\r\n"
            request << line.chomp
          end
          headers << request.grep(/\AAuthorization:/i)
          response = if i.zero?
                       "302 Found\r\nLocation: http://download.invalid:#{port}/asset"
                     else
                       "200 OK"
                     end
          socket.write("HTTP/1.1 #{response}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        ensure
          socket.close
        end
      end
    end
    begin
      args = ["curl", "--silent", "--show-error", "--fail", "--location", "--noproxy", "*", "--max-time", "8",
              "--resolve", "api.github.com:#{port}:127.0.0.1", "--resolve", "download.invalid:#{port}:127.0.0.1",
              "http://api.github.com:#{port}/release"]
      output, status = Open3.capture2e(env, "bash", helper, *args)
      raise "curl fixture failed: #{output}" unless status.success? && listener.join(2)
      auth = "Authorization: Basic " + Base64.strict_encode64("x-access-token:fixture-token")
      raise "credential scope mismatch" unless headers == [[auth], []]
    ensure
      listener.kill
      listener.join
    end
  end
  raise "credentials remained after success" unless Dir.empty?(dir)
  _output, status = Open3.capture2e(env, "bash", helper, "bash", "-c", '[[ -z ${SPC_GITHUB_API_TOKEN+x} ]] && exit 9')
  raise "failure or cleanup lost" unless status.exitstatus == 9 && Dir.empty?(dir)
end
puts "Builder selection, archive verification, Zig setup, API credential scope and cleanup verified"
