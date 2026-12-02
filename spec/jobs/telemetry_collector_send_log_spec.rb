require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'json'
require 'open3'

describe 'send_log_spec' do
  let(:jq_binary) { `command -v jq 2>/dev/null`.strip }
  let(:template_content) do
    File.read(File.join(__dir__, '../../jobs/telemetry-collector/templates/telemetry-collect-send.erb'))
  end

  let(:pre_start_template) do
    File.read(File.join(__dir__, '../../jobs/telemetry-collector/templates/pre-start.erb'))
  end

  let(:properties) do
    {
      'telemetry' => {
        'env_type' => 'production',
        'api_key' => 'test-api-key',
        'proxy_settings' => {
          'proxy_username' => '',
          'proxy_password' => '',
          'proxy_domain' => '',
          'no_proxy' => '',
          'http_proxy' => '',
          'https_proxy' => ''
        }
      },
      'audit_mode' => false,
      'opsmanager' => { 'auth' => { 'hostname' => 'opsman.example.com' } }
    }
  end

  def run_send(dir, config_path: nil, jq: true, send_modes: {})
    data_dir = File.join(dir, 'data')
    working_dir = File.join(data_dir, 'run')
    tar_dir = File.join(data_dir, 'telemetry-collector')
    log_dir = File.join(dir, 'sys-log', 'telemetry-collector')
    bin_dir = File.join(dir, 'bin')
    FileUtils.mkdir_p([data_dir, tar_dir, bin_dir, File.dirname(working_dir)])

    config_path ||= File.join(dir, 'collect.yml')
    pre_start_path = File.join(dir, 'pre-start-collect.yml')
    [config_path, pre_start_path].each { |path| File.write(path, "---\n") }

    cli_path = File.join(bin_dir, 'telemetry-cli-linux')
    sends_path = File.join(dir, 'sends')
    cli_script = <<~SH
      #!/bin/bash
      if [ "$1" = "collect" ]; then
        touch "#{tar_dir}/one.tar" "#{tar_dir}/two.tar" "#{tar_dir}/three.tar"
        exit 0
      fi
      if [ "$1" = "send" ]; then
        printf '%s\\n' "$3" >> "#{sends_path}"
        case "$3" in
          *one.tar) exit #{send_modes.fetch('one', 0)} ;;
          *two.tar) exit #{send_modes.fetch('two', 0)} ;;
          *three.tar) exit #{send_modes.fetch('three', 0)} ;;
        esac
      fi
    SH
    File.write(cli_path, cli_script)
    FileUtils.chmod(0755, cli_path)

    chown_path = File.join(bin_dir, 'chown')
    File.write(chown_path, "#!/bin/bash\nexit 0\n")
    FileUtils.chmod(0755, chown_path)

    jq_calls_path = File.join(dir, 'jq-calls')
    jq_binary = `command -v jq 2>/dev/null`.strip
    if jq && !jq_binary.empty?
      jq_path = File.join(bin_dir, 'jq')
      File.write(jq_path, "#!/bin/bash\nprintf 'called\\n' >> '#{jq_calls_path}'\nexec '#{jq_binary}' \"$@\"\n")
      FileUtils.chmod(0755, jq_path)
    end

    script = compile_erb_template(template_content, properties)
      .gsub('COLLECTOR_BIN=/var/vcap/packages/telemetry-cli/telemetry-cli-linux', "COLLECTOR_BIN=#{cli_path}")
      .gsub('/var/vcap/data/tmp/telemetry-collector', working_dir)
      .gsub('/var/vcap/data/telemetry-collector', tar_dir)
      .gsub('/var/vcap/jobs/telemetry-collector/config/pre-start-collect.yml', pre_start_path)
      .gsub('/var/vcap/jobs/telemetry-collector/config/collect.yml', config_path)
      .gsub('/var/vcap/sys/log/telemetry-collector', log_dir)
    script = script.gsub('command -v jq >/dev/null 2>&1', 'false') unless jq

    script_path = File.join(dir, 'telemetry-collect-send.sh')
    File.write(script_path, "export PATH=\"#{bin_dir}:${PATH}\"\n" + script)
    FileUtils.chmod(0755, script_path)
    output = `bash #{script_path} #{config_path} 2>&1`
    { status: $?.exitstatus, output: output, log_dir: log_dir, sends_path: sends_path,
      jq_called: File.exist?(jq_calls_path) }
  end

  def log_lines(path)
    return [] unless File.exist?(path)

    File.readlines(path, chomp: true)
  end

  ['jq', 'no-jq'].each do |mode|
    it "cron config path writes scheduled run text (#{mode})" do
      skip 'jq is not on PATH' if mode == 'jq' && jq_binary.empty?

      Dir.mktmpdir do |dir|
        result = run_send(dir, jq: mode == 'jq')
        lines = log_lines(File.join(result[:log_dir], 'send-success.log'))

        expect(result[:status]).to eq(0)
        expect(lines.length).to eq(3)
        expect(lines.map { |line| JSON.parse(line)['message'] }.uniq)
          .to eq(['Telemetry sent successfully during scheduled run'])
        expect(result[:jq_called]).to be(true) if mode == 'jq'
      end
    end

    it "pre-start config path keeps startup text (#{mode})" do
      skip 'jq is not on PATH' if mode == 'jq' && jq_binary.empty?

      Dir.mktmpdir do |dir|
        pre_start_path = File.join(dir, 'pre-start-collect.yml')
        result = run_send(dir, config_path: pre_start_path, jq: mode == 'jq')
        lines = log_lines(File.join(result[:log_dir], 'send-success.log'))

        expect(result[:status]).to eq(0)
        expect(lines.map { |line| JSON.parse(line)['message'] }.uniq)
          .to eq(['Telemetry sent successfully during startup'])
        expect(result[:jq_called]).to be(true) if mode == 'jq'
      end
    end
  end

  ['jq', 'no-jq'].each do |mode|
    it "a path ending in pre-start-collect.yml elsewhere is a scheduled run (#{mode})" do
      skip 'jq is not on PATH' if mode == 'jq' && jq_binary.empty?

      Dir.mktmpdir do |dir|
        config_path = File.join(dir, 'elsewhere', 'pre-start-collect.yml')
        FileUtils.mkdir_p(File.dirname(config_path))
        result = run_send(dir, config_path: config_path, jq: mode == 'jq')
        lines = log_lines(File.join(result[:log_dir], 'send-success.log'))

        expect(result[:status]).to eq(0)
        expect(lines.map { |line| JSON.parse(line)['message'] }.uniq)
          .to eq(['Telemetry sent successfully during scheduled run'])
        expect(result[:jq_called]).to be(true) if mode == 'jq'
      end
    end
  end

  it 'read-only success log warns and sends all 3 tars' do
    skip 'root can write read-only files' if Process.uid == 0

    Dir.mktmpdir do |dir|
      log_dir = File.join(dir, 'sys-log', 'telemetry-collector')
      FileUtils.mkdir_p(log_dir)
      log_path = File.join(log_dir, 'send-success.log')
      File.write(log_path, '')
      FileUtils.chmod(0444, log_path)

      result = run_send(dir)

      expect(result[:status]).to eq(0)
      expect(result[:output]).to include("WARNING: could not write to #{log_path}")
      expect(File.readlines(result[:sends_path]).length).to eq(3)
    end
  end

  it 'read-only failure log warns and sends all 3 tars' do
    skip 'root can write read-only files' if Process.uid == 0

    Dir.mktmpdir do |dir|
      log_dir = File.join(dir, 'sys-log', 'telemetry-collector')
      FileUtils.mkdir_p(log_dir)
      log_path = File.join(log_dir, 'send-failures.log')
      File.write(log_path, '')
      FileUtils.chmod(0444, log_path)

      result = run_send(dir, send_modes: { 'one' => 1, 'two' => 1, 'three' => 1 })

      expect(result[:status]).to eq(0)
      expect(result[:output]).to include("WARNING: could not write to #{log_path}")
      expect(File.readlines(result[:sends_path]).length).to eq(3)
    end
  end

  it 'log dir cannot be created warns and continues' do
    Dir.mktmpdir do |dir|
      log_dir = File.join(dir, 'sys-log', 'telemetry-collector')
      FileUtils.mkdir_p(File.dirname(log_dir))
      File.write(log_dir, 'block directory creation')

      result = run_send(dir)

      expect(result[:status]).to eq(0)
      expect(result[:output]).to include("WARNING: could not write to #{File.join(log_dir, 'send-success.log')}")
      expect(File.readlines(result[:sends_path]).length).to eq(3)
    end
  end

  it 'mixed results write one valid JSON line per tar' do
    Dir.mktmpdir do |dir|
      result = run_send(dir, send_modes: { 'two' => 1 })
      success_lines = log_lines(File.join(result[:log_dir], 'send-success.log'))
      failure_lines = log_lines(File.join(result[:log_dir], 'send-failures.log'))

      expect(result[:status]).to eq(0)
      expect(success_lines.length).to eq(2)
      expect(failure_lines.length).to eq(1)
      successes = success_lines.map { |line| JSON.parse(line) }
      failures = failure_lines.map { |line| JSON.parse(line) }
      expect(successes.map { |entry| File.basename(entry['tar_file']) }).to contain_exactly('one.tar', 'three.tar')
      expect(failures.map { |entry| File.basename(entry['tar_file']) }).to contain_exactly('two.tar')
    end
  end

  it 'pre-start chowns exactly the two send logs after the send, with no new -R or chmod' do
    send_line = pre_start_template.index('/var/vcap/jobs/telemetry-collector/bin/telemetry-collect-send')
    exit_check = pre_start_template.index('if [ "${exit_code:-0}" -ne 0 ]')
    repair_block = pre_start_template[send_line...exit_check]

    expected_loop = [
      'for send_log in /var/vcap/sys/log/telemetry-collector/send-success.log \\',
      '                /var/vcap/sys/log/telemetry-collector/send-failures.log; do'
    ].join("\n")
    expect(repair_block).to include(expected_loop)
    loop_paths = repair_block[/for send_log in (.*?)\s*; do/m, 1]
      &.split(/\\\s*|\s+/)
      &.reject(&:empty?)
    expect(loop_paths).to eq([
      '/var/vcap/sys/log/telemetry-collector/send-success.log',
      '/var/vcap/sys/log/telemetry-collector/send-failures.log'
    ])
    expect(repair_block).to include('if [ -e "${send_log}" ]; then')
    expect(repair_block).to include('chown vcap:vcap "${send_log}"')
    expect(repair_block).to include('WARNING: could not chown ${send_log} to vcap:vcap')
    expect(repair_block).to match(/chown vcap:vcap "\$\{send_log\}" \|\| echo "WARNING: could not chown[^\n]+>&2 \|\| true/)
    expect(repair_block).not_to include('chown -R')
    expect(repair_block).not_to include('chmod')
    expect(template_content).to match(/printf "WARNING: could not write to %s\\n" "\$\{log_file\}" >&2 \|\| true/)
  end

  it 'pre-start warns when a send log chown fails and returns the collect result' do
    Dir.mktmpdir do |dir|
      log_dir = File.join(dir, 'sys-log', 'telemetry-collector')
      bin_dir = File.join(dir, 'bin')
      FileUtils.mkdir_p([log_dir, bin_dir])
      %w[send-success.log send-failures.log].each { |name| File.write(File.join(log_dir, name), '') }

      send_path = File.join(bin_dir, 'telemetry-collect-send')
      send_marker = File.join(dir, 'send-called')
      File.write(send_path, "#!/bin/bash\ntouch #{send_marker}\nexit 7\n")
      FileUtils.chmod(0755, send_path)

      chown_path = File.join(bin_dir, 'chown')
      File.write(chown_path, <<~SH)
        #!/bin/bash
        case "$*" in
          *send-success.log*|*send-failures.log*) exit 1 ;;
          *) exit 0 ;;
        esac
      SH
      FileUtils.chmod(0755, chown_path)

      cron_source = File.join(dir, 'telemetry-collector-cron')
      cron_destination = File.join(dir, 'cron.d', 'telemetry-collector-cron')
      File.write(cron_source, 'cron config')
      FileUtils.mkdir_p(File.dirname(cron_destination))

      script = compile_erb_template(pre_start_template, properties)
        .gsub('/var/vcap/sys/log', File.join(dir, 'sys-log'))
        .gsub('/var/vcap/jobs/telemetry-collector/bin/telemetry-collect-send', send_path)
        .gsub('/var/vcap/jobs/telemetry-collector/config/telemetry-collector-cron', cron_source)
        .gsub('/etc/cron.d/telemetry-collector-cron', cron_destination)
      expect(script).not_to include('/etc/cron.d')
      script_path = File.join(dir, 'pre-start.sh')
      File.write(script_path, "export PATH=\"#{bin_dir}:${PATH}\"\n" + script)
      FileUtils.chmod(0755, script_path)

      _stdout, stderr, status = Open3.capture3('bash', script_path)

      expect(stderr).to include('WARNING: could not chown')
      expect(File.exist?(send_marker)).to be(true)
      expect(File.exist?(cron_destination)).to be(false)
      expect(status.exitstatus).to eq(7)
    end
  end
end
