# Unless explicitly stated otherwise all files in this repository are licensed under the Apache 2.0 License.
# This product includes software developed at Datadog (https://www.datadoghq.com/).
# Copyright 2022-Present Datadog, Inc.

# Unit tests for the buildpack's runtime Ruby scripts.
#
# These scripts run at app start under the buildpack's embedded Ruby (see
# scripts/prepare.sh for the pinned version). Every script is executed end to
# end, because a script that CI never runs can ship broken. CI runs this suite
# with the embedded Ruby on each supported stack (see test/stack_test.sh).

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'yaml'
require 'open3'
require 'socket'
require 'timeout'

SCRIPTS_DIR = File.expand_path('../lib/scripts', __dir__)

# Env vars the scripts read. Cleared by default so the caller's environment
# (e.g. a staged app's DD_TAGS) cannot leak into a test.
SCRIPT_ENV_VARS = %w[
  DATADOG_DIR DD_TAGS TAGS DD_TAGS_SEP DD_NODE_AGENT_TAGS VCAP_APPLICATION
  CF_INSTANCE_IP CF_INSTANCE_GUID LOGS_CONFIG LOGS_CONFIG_DIR DD_UPDATE_SCRIPT_WARMUP
].freeze

def script_env(env)
  SCRIPT_ENV_VARS.to_h { |name| [name, nil] }.merge(env)
end

def run_ruby(*args, env: {}, stdin: '')
  Open3.capture2e(script_env(env), RbConfig.ruby, *args, stdin_data: stdin)
end

def tag_set(output)
  output.strip.split(',').sort
end

class ScriptCoverageTest < Minitest::Test
  # A customer hit a script error that CI never caught because the script was
  # never run. Fail when a runtime script has no test in this file.
  def test_every_runtime_script_is_exercised
    this_file = File.read(__FILE__)
    untested = Dir[File.join(SCRIPTS_DIR, '*.rb')].map { |p| File.basename(p) }.reject do |name|
      this_file.include?("File.join(SCRIPTS_DIR, '#{name}')")
    end
    assert_empty untested, "runtime scripts without an end-to-end test: #{untested.join(', ')}"
  end
end

class DeprecatedApiScanTest < Minitest::Test
  # File.exists?/Dir.exists? were removed in Ruby 3.2. Guard against anyone
  # reintroducing them anywhere in the runtime scripts.
  def test_no_deprecated_file_predicates
    offenders = Dir[File.join(SCRIPTS_DIR, '*.rb')].select do |path|
      File.read(path).match?(/\b(?:File|Dir)\.exists\?/)
    end
    assert_empty offenders,
      "deprecated File.exists?/Dir.exists? found (removed in Ruby 3.2): #{offenders.join(', ')}"
  end
end

class UpdateDatadogConfigTest < Minitest::Test
  SCRIPT = File.join(SCRIPTS_DIR, 'update_datadog_config.rb')

  # datadog.yaml uses YAML anchors (tags: &1 / dogstatsd_tags: *1). Since Psych
  # 4 (Ruby 3.1) YAML.load rejects aliases unless aliases: true. This must parse.
  def test_read_yaml_file_resolves_aliases
    Dir.mktmpdir do |dir|
      yaml_path = File.join(dir, 'datadog.yaml')
      File.write(yaml_path, "tags: &1\n- env:test\ndogstatsd_tags: *1\n")

      out, status = run_ruby('-r', SCRIPT, '-e',
        'd = read_yaml_file(ARGV[0]); print(d["tags"] == d["dogstatsd_tags"] && d["tags"] == ["env:test"])',
        yaml_path)

      assert status.success?, "script crashed parsing anchored YAML:\n#{out}"
      assert_equal 'true', out, "aliases not resolved to the same value:\n#{out}"
    end
  end

  TEMPLATE = File.expand_path('../lib/dist/datadog.yaml', __dir__)

  # Runs twice on the shipped template: the first run writes tags, and YAML.dump
  # emits them as an anchor/alias pair that the second run must parse back.
  def test_writes_tags_into_shipped_datadog_yaml
    Dir.mktmpdir do |dir|
      Dir.mkdir(File.join(dir, 'dist'))
      config_path = File.join(dir, 'dist', 'datadog.yaml')
      File.write(config_path, File.read(TEMPLATE))
      File.write(File.join(dir, '.dd_tags.txt'), 'env:prod,service:my svc')
      File.write(File.join(dir, 'node_agent_tags.txt'), 'app_id:abc')

      2.times do
        out, status = run_ruby(SCRIPT, env: { 'DATADOG_DIR' => dir })
        assert status.success?, "update_datadog_config.rb crashed:\n#{out}"
      end

      config = YAML.load_file(config_path, aliases: true)
      assert_equal %w[app_id:abc env:prod service:my_svc], config['tags'].sort
      assert_equal config['tags'], config['dogstatsd_tags']
      assert_equal true, config['cloud_foundry'], 'unrelated template keys were not preserved'
    end
  end
end

class UpdateTagsTest < Minitest::Test
  SCRIPT = File.join(SCRIPTS_DIR, 'update_tags.rb')

  # Runs the script end to end. Exercises File.exist?(startup_time) and
  # File.exist?(node_agent_tags.txt); a deprecated-API drift crashes it here.
  def test_merges_existing_node_agent_tags_within_warmup
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'startup_time'), Time.now.to_i.to_s)
      File.write(File.join(dir, 'node_agent_tags.txt'), 'existing:tag')

      out, status = run_ruby(SCRIPT,
        env: { 'DATADOG_DIR' => dir, 'DD_NODE_AGENT_TAGS' => 'incoming:tag' })

      assert status.success?, "update_tags.rb crashed:\n#{out}"
      written = File.read(File.join(dir, 'node_agent_tags.txt')).split(',')
      assert_includes written, 'incoming:tag'
      assert_includes written, 'existing:tag'
    end
  end
end

class GetTagsTest < Minitest::Test
  SCRIPT = File.join(SCRIPTS_DIR, 'get_tags.rb')

  # Covers every tag source the script merges, and the normalization applied to
  # them, since its output becomes DD_TAGS for the agent and the tracers.
  def test_collects_tags_from_all_sources
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'node_agent_tags.txt'), "file:tag\n")
      File.write(File.join(dir, 'VERSION'), "9.9.9\n")

      out, status = run_ruby(SCRIPT, env: {
        'DATADOG_DIR' => dir,
        'VCAP_APPLICATION' => JSON.dump(
          'application_id' => 'id1', 'name' => 'my app', 'instance_index' => 0,
          'space_name' => 'dev', 'uris' => ['a.example.com']
        ),
        'CF_INSTANCE_IP' => '10.0.0.1',
        'CF_INSTANCE_GUID' => 'guid1',
        # The JSON-valued tag contains separator commas and must be dropped.
        'DD_NODE_AGENT_TAGS' => 'node:n1,labels:{"a":"1","b":"2"}',
        'TAGS' => 'team:a team:b',
        'DD_TAGS' => 'env:prod,service:my svc',
      })

      assert status.success?, "get_tags.rb crashed:\n#{out}"
      assert_equal %w[
        application_id:id1 application_name:my_app buildpack_version:9.9.9
        cf_instance_ip:10.0.0.1 container_id:guid1 env:prod file:tag instance_index:0
        node:n1 service:my_svc space_name:dev team:a team:b uri:a.example.com
      ], tag_set(out)
    end
  end
end

class ParseEnvVarsTest < Minitest::Test
  SCRIPT = File.join(SCRIPTS_DIR, 'parse_env_vars.rb')

  # The output file is sourced by the runtime shell scripts, so each line must
  # stay a valid export and only DD_TAGS/TAGS may keep their spaces.
  def test_sanitizes_exported_env_file
    Dir.mktmpdir do |dir|
      src = File.join(dir, 'raw')
      dest = File.join(dir, 'out')
      File.write(src, <<~ENV)
        # comment
        export DD_ENV='my env'
        export DD_TAGS='a:b c:d'
        export TAGS='x y'
        export DD_EMPTY=''
        not an assignment
        export DD_URL='a=b c'
      ENV

      out, status = run_ruby(SCRIPT, src, dest)

      assert status.success?, "parse_env_vars.rb crashed:\n#{out}"
      assert_equal <<~ENV, File.read(dest)
        export DD_ENV='my_env'
        export DD_TAGS='a:b c:d'
        export TAGS='x y'
        export DD_URL='a=b_c'
      ENV
    end
  end
end

class NcTest < Minitest::Test
  SCRIPT = File.join(SCRIPTS_DIR, 'nc.rb')

  # nc.rb forwards stdout/stderr lines to the agent's log port and must exit
  # once the agent closes the connection, so the caller can reconnect.
  def test_forwards_lines_and_exits_when_peer_closes
    server = TCPServer.new('127.0.0.1', 0)
    Open3.popen2e(script_env({}), RbConfig.ruby, SCRIPT, server.addr[1].to_s) do |stdin, out, wait|
      conn = nil
      begin
        stdin.write("line1\nline2\n")
        stdin.flush
        Timeout.timeout(10) do
          conn = server.accept
          assert_equal "line1\n", conn.gets
          assert_equal "line2\n", conn.gets
        end
        conn.close
        status = Timeout.timeout(10) { wait.value }
        assert_equal 1, status.exitstatus, "unexpected exit:\n#{out.read}"
      ensure
        # popen2e joins the child on block exit, so a regressed nc.rb that never
        # exits would hang the suite instead of failing it.
        conn.close if conn && !conn.closed?
        Process.kill(:KILL, wait.pid) if wait.alive?
      end
    end
  ensure
    server&.close
  end
end

class CreateLogsConfigTest < Minitest::Test
  SCRIPT = File.join(SCRIPTS_DIR, 'create_logs_config.rb')

  # Points LOGS_CONFIG_DIR at a missing dir so the Dir.mkdir unless
  # File.exist?(dir) branch runs; a deprecated-API drift crashes it here.
  def test_writes_logs_config_and_creates_missing_dir
    Dir.mktmpdir do |base|
      logs_dir = File.join(base, 'logs') # single missing level; Dir.mkdir is not recursive

      out, status = run_ruby(SCRIPT, env: {
        'DATADOG_DIR' => base,
        'LOGS_CONFIG_DIR' => logs_dir,
        'LOGS_CONFIG' => JSON.dump([{ 'type' => 'file', 'port' => '10514' }]),
        'DD_TAGS' => 'env:test',
        'DD_NODE_AGENT_TAGS' => 'app_id:abc',
      })

      assert status.success?, "create_logs_config.rb crashed:\n#{out}"
      logs_yaml = File.join(logs_dir, 'logs.yaml')
      assert File.exist?(logs_yaml), "logs.yaml not written:\n#{out}"
      config = JSON.parse(File.read(logs_yaml))
      assert_equal 10514, config['logs'].first['port']
      assert_includes config['logs'].first['tags'], 'env:test'
    end
  end

  # Without DD_NODE_AGENT_TAGS, node tags come from node_agent_tags.txt.
  def test_falls_back_to_node_agent_tags_file
    Dir.mktmpdir do |base|
      File.write(File.join(base, 'node_agent_tags.txt'), 'app_id:abc,space:s1')

      out, status = run_ruby(SCRIPT, env: {
        'DATADOG_DIR' => base,
        'LOGS_CONFIG_DIR' => base,
        'LOGS_CONFIG' => JSON.dump([{ 'type' => 'tcp', 'port' => '10514' }]),
      })

      assert status.success?, "create_logs_config.rb crashed:\n#{out}"
      tags = JSON.parse(File.read(File.join(base, 'logs.yaml')))['logs'].first['tags']
      assert_equal %w[app_id:abc space:s1], tags.sort
    end
  end
end

class TagRefreshFlowTest < Minitest::Test
  GET_TAGS = File.join(SCRIPTS_DIR, 'get_tags.rb')
  UPDATE_TAGS = File.join(SCRIPTS_DIR, 'update_tags.rb')
  UPDATE_CONFIG = File.join(SCRIPTS_DIR, 'update_datadog_config.rb')

  # Replays update_agent_config.sh after warmup when the agent pushes changed
  # CAPI labels. A replaced label must disappear: get_tags.rb folds in the
  # previous node_agent_tags.txt, so preferring its output over the startup
  # snapshot would accumulate every label ever seen.
  def test_changed_label_replaces_previous_one_after_warmup
    Dir.mktmpdir do |dir|
      Dir.mkdir(File.join(dir, 'dist'))
      config_path = File.join(dir, 'dist', 'datadog.yaml')
      File.write(config_path, File.read(UpdateDatadogConfigTest::TEMPLATE))
      base_env = { 'DATADOG_DIR' => dir, 'CF_INSTANCE_GUID' => 'guid1' }

      # run-datadog.sh: snapshot the startup tags.
      startup_tags, status = run_ruby(GET_TAGS, env: base_env)
      assert status.success?, startup_tags
      File.write(File.join(dir, '.dd_tags.txt'), startup_tags)
      File.write(File.join(dir, 'startup_time'), (Time.now.to_i - 1000).to_s)

      %w[team:a team:b].each do |label|
        env = base_env.merge('DD_NODE_AGENT_TAGS' => "app_instance_guid:x,#{label}")
        dd_tags, status = run_ruby(GET_TAGS, env: env)
        assert status.success?, dd_tags
        env = env.merge('DD_TAGS' => dd_tags.strip)
        [UPDATE_TAGS, UPDATE_CONFIG].each do |script|
          out, status = run_ruby(script, env: env)
          assert status.success?, "#{File.basename(script)} crashed:\n#{out}"
        end
      end

      assert_equal %w[container_id:guid1 team:b], File.read(File.join(dir, 'node_agent_tags.txt')).split(',').sort
      assert_equal %w[container_id:guid1 team:b], YAML.load_file(config_path, aliases: true)['tags'].sort
    end
  end
end

class MonitDatadogTest < Minitest::Test
  RUN_DATADOG = File.expand_path('../lib/run-datadog.sh', __dir__)
  BUILDPACK_LIB = File.expand_path('../lib', __dir__)

  # Stubs record every successful start with a timestamp, then idle until
  # killed, keeping a command line that matches the AGENT_CMD/DOGSTATSD_CMD
  # pgrep patterns. STUB_CRASH=1 makes them exit right after starting.
  STUB = <<~'SH'
    #!/usr/bin/env bash
    name=$(basename "$0")
    if [ "$1" = "stop" ]; then
      kill "$(cat "${DATADOG_DIR}/run/${name}.pid")" 2>/dev/null
      exit 0
    fi
    if [ "$1" = "run" ]; then
      # Like the real agent's pidfile.WritePID: refuse to start while the
      # pidfile names a pid with a /proc entry, which includes zombies.
      pidfile="${DATADOG_DIR}/run/${name}.pid"
      [ -f "${pidfile}" ] && [ -e "/proc/$(cat "${pidfile}")" ] && exit 1
      echo $$ > "${pidfile}"
    fi
    date +%s >> "${DATADOG_DIR}/${name}_starts"
    [ "${STUB_CRASH:-}" = "1" ] && [ "${name}" != "trace-agent" ] && exit 1
    while :; do sleep 1; done
  SH

  def setup
    @dir = Dir.mktmpdir
    FileUtils.cp_r(File.join(BUILDPACK_LIB, 'scripts'), @dir)
    FileUtils.cp_r(File.join(BUILDPACK_LIB, 'dist'), @dir)
    File.write(File.join(@dir, '.global_env'), '')
    %w[agent dogstatsd trace-agent].each do |name|
      File.write(File.join(@dir, name), STUB)
      File.chmod(0o755, File.join(@dir, name))
    end
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  # Sources run-datadog.sh and then execs into an "app" that never reaps its
  # children, like the CF launcher does, so a killed agent stays a zombie.
  # slow_tags makes get_tags.rb, which start_datadog runs, take that many seconds.
  def with_app(env = {}, app: 'sleep 600', slow_tags: nil)
    path = "#{File.dirname(RbConfig.ruby)}:#{ENV.fetch('PATH')}"
    path = "#{slow_ruby(slow_tags)}:#{path}" if slow_tags
    env = script_env(env.merge('DATADOG_DIR' => @dir, 'DD_API_KEY' => 'dummy', 'PATH' => path))
    Open3.popen2e(env, 'bash', '-c', ". \"$0\"; exec #{app}", RUN_DATADOG, pgroup: true) do |_stdin, out, wait|
      drainer = Thread.new { out.read }
      begin
        yield
      ensure
        Process.kill(:KILL, -wait.pid) rescue Errno::ESRCH
        drainer.kill
      end
    end
  end

  # Returns a directory holding a ruby wrapper that delays get_tags.rb.
  def slow_ruby(seconds)
    bin = File.join(@dir, 'slowbin')
    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, 'ruby'), <<~SH)
      #!/usr/bin/env bash
      case "$1" in *get_tags.rb) sleep #{seconds} ;; esac
      exec #{RbConfig.ruby} "$@"
    SH
    File.chmod(0o755, File.join(bin, 'ruby'))
    bin
  end

  def monit_log
    path = File.join(@dir, 'monit.log')
    File.exist?(path) ? File.read(path) : ''
  end

  def starts(name)
    path = File.join(@dir, "#{name}_starts")
    File.exist?(path) ? File.read(path).split.map(&:to_i) : []
  end

  def wait_until(seconds)
    deadline = Time.now + seconds
    until yield
      return false if Time.now > deadline
      sleep 0.2
    end
    true
  end

  # Regression for #292: an agent that dies outside a tags_updated cycle must be
  # restarted, in whichever mode is configured, without restarting a live one.
  { 'agent' => {}, 'dogstatsd' => { 'DD_RUN_AGENT' => 'false' } }.each do |name, env|
    define_method("test_restarts_dead_#{name}") do
      with_app(env) do
        pidfile = File.join(@dir, 'run', "#{name}.pid")
        assert wait_until(20) { starts(name).size == 1 && File.file?(pidfile) }, "#{name} never started"
        sleep 3
        assert_equal 1, starts(name).size, "a running #{name} was restarted"

        Process.kill(:KILL, File.read(pidfile).to_i)

        assert wait_until(15) { starts(name).size == 2 }, "dead #{name} was not restarted"
        assert_includes File.read(File.join(@dir, 'monit.log')), 'datadog agent is not running, restarting it'
      end
    end
  end

  # An agent that keeps dying must not be restarted every second.
  def test_backs_off_when_agent_keeps_dying
    with_app({ 'STUB_CRASH' => '1' }) do
      assert wait_until(30) { starts('agent').size >= 5 }, "only #{starts('agent').size} agent starts"
      gaps = starts('agent').each_cons(2).map { |a, b| b - a }
      assert_operator gaps.last, :>=, 3, "restart gaps did not grow: #{gaps}"
    end
  end

  # The backoff must start once a restart has finished, so a slow restart does
  # not shorten it. The 4th restart waits 4s after a restart that took 4s.
  def test_backoff_starts_after_restart_finishes
    with_app({ 'STUB_CRASH' => '1' }, slow_tags: 4) do
      assert wait_until(90) { starts('agent').size >= 5 }, "only #{starts('agent').size} agent starts"
      gaps = starts('agent').each_cons(2).map { |a, b| b - a }
      assert_operator gaps[3], :>=, 7, "slow restarts shortened the backoff: #{gaps}"
    end
  end

  # monit.log is where an unexpected monit exit gets diagnosed, so a clean
  # shutdown with the app must not be logged as a failure.
  def test_logs_clean_exit_when_app_stops
    with_app(app: 'sleep 8') do
      assert wait_until(20) { File.file?(File.join(@dir, 'run', 'agent.pid')) }, 'agent never started'
      # A trace-agent that died and was reaped leaves a stale pidfile, so the
      # last kill on shutdown fails.
      File.write(File.join(@dir, 'run', 'trace-agent.pid'), '999999')
      assert wait_until(20) { monit_log.include?('exiting with status') }, 'monit did not exit with the app'
      assert_includes monit_log, 'exiting with status 0'
    end
  end
end

class RedirectTest < Minitest::Test
  UTILS = File.join(SCRIPTS_DIR, 'utils.sh')
  # Far above the 64 KiB pipe buffer.
  PAYLOAD = (('x' * 99) + "\n") * 10_000

  # Runs utils.sh's redirect() the way redirect-logs.sh does, as the only reader
  # of the app's log pipe, and yields its stdin. Kills the whole process group
  # afterwards, since redirect loops forever and spawns nc/cat children.
  def with_redirect(port)
    env = script_env('STD_LOG_COLLECTION_PORT' => port.to_s, 'DD_UPDATE_SCRIPT_LOG_LEVEL' => 'ERROR')
    Open3.popen2e(env, 'bash', '-c', '. "$0"; redirect', UTILS, pgroup: true) do |stdin, out, wait|
      drainer = Thread.new { out.read }
      begin
        yield stdin
      ensure
        Process.kill(:KILL, -wait.pid) rescue Errno::ESRCH
        drainer.kill
      end
    end
  end

  def write_payload(stdin)
    writer = Thread.new { stdin.write(PAYLOAD) }
    finished = writer.join(10)
    writer.kill unless finished
    finished
  end

  # Regression for #292: with the agent down, the app must not block on stdout.
  def test_app_does_not_block_when_agent_is_down
    closed_port = TCPServer.open('127.0.0.1', 0) { |s| s.addr[1] }

    with_redirect(closed_port) do |stdin|
      assert write_payload(stdin), 'writing app logs blocked while the agent was unreachable'
    end
  end

  # Draining must only happen while the agent is unreachable, never steal lines.
  def test_forwards_every_line_when_agent_is_up
    server = TCPServer.new('127.0.0.1', 0)

    with_redirect(server.addr[1]) do |stdin|
      conn = Timeout.timeout(10) { server.accept }
      reader = Thread.new { conn.read(PAYLOAD.bytesize) }
      assert write_payload(stdin), 'writing app logs blocked while the agent was up'
      received = reader.join(10)&.value
      assert_equal PAYLOAD.bytesize, received&.bytesize, 'not every forwarded byte reached the agent'
      assert_equal PAYLOAD, received
    ensure
      conn&.close
    end
  ensure
    server&.close
  end
end
