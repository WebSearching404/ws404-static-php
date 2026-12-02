require "base64"
require "digest"
require "open3"
require "socket"
require "tmpdir"
require "yaml"

root = File.expand_path("..", __dir__)
workflow = YAML.load_file("#{root}/.github/workflows/build.yml")
step = workflow.fetch("jobs").fetch("build").fetch("steps").find { |s| s["id"] == "spc" }
pinned = step.fetch("env").fetch("TESTED_SPC_REF")
raise "expected a pinned builder release" unless pinned.match?(/\A\d+\.\d+\.\d+\z/)
raise "expected a SHA-256" unless step.fetch("env").fetch("TESTED_SPC_SHA256").match?(/\A[0-9a-f]{64}\z/)

Dir.mktmpdir do |dir|
  # Exercise the actual selection and digest check. Stop at extraction.
  File.write("#{dir}/curl", <<~'SH')
    #!/bin/bash
    printf '%s\n' "${!#}" > "$RUNNER_TEMP/url"
    while [[ "$1" != "-o" ]]; do shift; done
    printf 'fixture' > "$2"
  SH
  File.write("#{dir}/tar", "#!/bin/bash\nexit 41\n")
  File.chmod(0755, "#{dir}/curl", "#{dir}/tar")
  checksum = Digest::SHA256.hexdigest("fixture")
  [["", checksum, true], [pinned, "0" * 64, false], ["alternate", checksum, true]].each do |ref, digest, should_extract|
    env = { "RUNNER_TEMP" => dir, "GITHUB_OUTPUT" => "#{dir}/output", "PATH" => "#{dir}:#{ENV.fetch("PATH")}",
            "TESTED_SPC_REF" => pinned, "TESTED_SPC_SHA256" => digest, "SPC_REF_INPUT" => ref }
    output, status = Open3.capture2e(env, "bash", "-c", step.fetch("run"))
    expected = ref.empty? ? pinned : ref
    raise "wrong builder selected" unless File.read("#{dir}/url").strip.end_with?("/#{expected}/spc-linux-x86_64.tar.gz")
    raise "incorrect verification result for #{expected}: #{output}" unless (status.exitstatus == 41) == should_extract && !status.success?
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
puts "Builder pin, archive verification, API credential scope and cleanup verified"
