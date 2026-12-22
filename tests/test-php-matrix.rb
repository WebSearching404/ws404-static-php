require "json"
require "open3"
require "yaml"

workflow = YAML.load_file(File.expand_path("../.github/workflows/build.yml", __dir__))
# Psych may parse an unquoted YAML 1.1 'on' key as true.
trigger = workflow.fetch("on") { workflow.fetch(true) }
inputs = trigger.fetch("workflow_dispatch").fetch("inputs")
default = JSON.parse(inputs.fetch("php-versions").fetch("default"))
raise "default release matrix is incomplete" unless default == %w[8.1 8.3 8.4]
matrix = workflow.fetch("jobs").fetch("build").fetch("strategy").fetch("matrix")
raise "custom dispatch matrix no longer used" unless matrix.fetch("php") == '${{ fromJSON(github.event.inputs.php-versions) }}'
%w[release-tag spc-ref].each do |name|
  raise "#{name} must default to empty" unless inputs.fetch(name).fetch("default") == ""
end
publish = workflow.fetch("jobs").fetch("publish")
raise "publish must depend on successful builds" unless publish.fetch("needs") == "build"
raise "publish must require a tag" unless publish.fetch("if") == "${{ github.event.inputs.release-tag != '' }}"
publisher = publish.fetch("steps").find { |step| step["name"] == "Publish" }
raise "publish must recheck the builder input" unless publisher.fetch("env").fetch("SPC_REF_INPUT") == '${{ github.event.inputs.spc-ref }}'

full = default + ["8.6"]
cases = [
  [default, "v-test", "", true],
  [["8.3"], "v-test", "alternate", true],
  [["8.6"], "", "", true],
  [["8.6"], "v-test", "", false],
  [full, "", "", true],
  [%w[8.3 8.6], "", "", true],
  [%w[8.3 8.6], "", "3.0.1", false],
  [full.reverse, "v-test", "", true],
  [full, "v-test", "", true],
  [full, "", "alternate", false],
  [full, "v-test", "alternate", false],
  [full, "v-test", "2.8.5", false],
  [full, "v-test", "3.0.1", false],
  [full + ["8.5"], "v-test", "", false],
  [full + ["8.6"], "v-test", "", false],
  [full + ["8.3"], "v-test", "", false],
  [default + [8.6], "v-test", "", false],
  [default + ["8.6.1"], "v-test", "", false],
  [[], "v-test", "", false],
  ["8.6", "v-test", "", false]
]
default.each { |minor| cases << [full - [minor], "v-test", "", false] }
cases.each do |versions, tag, ref, allowed|
  env = {"PHP_VERSIONS" => JSON.pretty_generate(versions), "RELEASE_TAG" => tag, "SPC_REF_INPUT" => ref}
  output, status = Open3.capture2e(env, "python3", File.expand_path("../scripts/php_matrix.py", __dir__))
  raise "#{versions} #{tag} #{ref}: #{output}" unless status.exitstatus == (allowed ? 0 : 1)
end
puts "Default dispatch, publish guard and #{cases.length} version matrix cases verified"
