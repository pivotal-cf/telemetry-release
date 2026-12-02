require 'spec_helper'
require 'etc'
require 'fileutils'
require 'open3'

ownership_skip_reason = nil
if ENV['REQUIRE_OWNERSHIP_TESTS'].to_s.empty?
  ownership_skip_reason = 'needs root and a vcap user (run via docker)'
elsif Process.uid != 0
  raise 'REQUIRE_OWNERSHIP_TESTS is set but the ownership spec is not running as root'
else
  begin
    Etc.getpwnam('vcap')
  rescue ArgumentError
    raise 'ownership spec is running as root but has no vcap user'
  end
end

describe 'log_ownership_spec' do
  let(:pre_start_template) do
    File.read(File.join(__dir__, '../../jobs/telemetry-collector/templates/pre-start.erb'))
  end

  let(:send_template) do
    File.read(File.join(__dir__, '../../jobs/telemetry-collector/templates/telemetry-collect-send.erb'))
  end

  let(:properties) do
    {
      'enabled' => true,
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

  let(:send_success_log) { '/var/vcap/sys/log/telemetry-collector/send-success.log' }
  let(:send_failure_log) { '/var/vcap/sys/log/telemetry-collector/send-failures.log' }
  let(:fake_cli_dir) { '/var/vcap/data/fake-cli' }
  let(:sends_path) { File.join(fake_cli_dir, 'sends') }

  before do
    skip ownership_skip_reason if ownership_skip_reason
    build_layout
  end

  def build_layout
    FileUtils.rm_rf('/var/vcap')
    FileUtils.rm_f('/etc/cron.d/telemetry-collector-cron')
    FileUtils.mkdir_p('/etc/cron.d')
    FileUtils.chown('root', 'root', '/etc/cron.d')
    FileUtils.chmod(0755, '/etc/cron.d')

    %w[
      /var/vcap/jobs/telemetry-collector/bin
      /var/vcap/jobs/telemetry-collector/config
      /var/vcap/packages/telemetry-cli
      /var/vcap/data/telemetry-collector
      /var/vcap/data/tmp
      /var/vcap/sys/log/telemetry-collector
      /var/vcap/data/fake-cli
    ].each { |path| FileUtils.mkdir_p(path) }

    FileUtils.chown_R('root', 'root', '/var/vcap')
    FileUtils.chown('vcap', 'vcap', '/var/vcap/data/telemetry-collector')
    FileUtils.chmod(0755, '/var/vcap/data/telemetry-collector')
    FileUtils.chmod(01777, '/var/vcap/data/tmp')
    FileUtils.chown('vcap', 'vcap', '/var/vcap/sys/log/telemetry-collector')
    FileUtils.chmod(0755, '/var/vcap/sys/log/telemetry-collector')
    FileUtils.chmod(01777, fake_cli_dir)
    # The fake CLI appends to this file as root (pre-start) and as vcap (cron).
    # Make it writable by both, so it does not hide real sends.
    FileUtils.touch(sends_path)
    FileUtils.chmod(0666, sends_path)

    write_config_files
    write_executable(
      '/var/vcap/jobs/telemetry-collector/bin/pre-start',
      compile_erb_template(pre_start_template, properties)
    )
    write_executable(
      '/var/vcap/jobs/telemetry-collector/bin/telemetry-collect-send',
      compile_erb_template(send_template, properties)
    )
    write_executable('/var/vcap/packages/telemetry-cli/telemetry-cli-linux', fake_cli_script)
  end

  def write_config_files
    config_dir = '/var/vcap/jobs/telemetry-collector/config'
    FileUtils.mkdir_p(config_dir)
    File.write(File.join(config_dir, 'pre-start-collect.yml'), "---\n")
    File.write(File.join(config_dir, 'collect.yml'), "---\n")
    File.write(File.join(config_dir, 'telemetry-collector-cron'), "* * * * * vcap /bin/true\n")
    FileUtils.chown_R('root', 'root', config_dir)
    FileUtils.chmod(0755, config_dir)
    Dir.glob(File.join(config_dir, '*')).each { |path| FileUtils.chmod(0644, path) }
  end

  def write_executable(path, content)
    File.write(path, content)
    FileUtils.chown('root', 'root', path)
    FileUtils.chmod(0755, path)
  end

  def fake_cli_script
    <<~'SH'
      #!/usr/bin/env bash
      set -eu
      control_dir=/var/vcap/data/fake-cli
      if [ "$1" = collect ]; then
        mode=$(cat "$control_dir/collect-mode" 2>/dev/null || printf ok)
        if [ "$mode" = fail ]; then
          exit 3
        fi
        count=$(cat "$control_dir/tar-count" 2>/dev/null || printf 1)
        index=1
        while [ "$index" -le "$count" ]; do
          : > "/var/vcap/data/telemetry-collector/tar-${index}.tar"
          index=$((index + 1))
        done
        exit 0
      fi
      if [ "$1" = send ]; then
        tar_path=$3
        printf '%s\n' "$tar_path" >> "$control_dir/sends"
        mode=$(cat "$control_dir/send-mode" 2>/dev/null || printf ok)
        [ "$mode" = ok ] && exit 0
        exit 1
      fi
      exit 2
    SH
  end

  def set_control(name, value)
    File.write(File.join(fake_cli_dir, name), "#{value}\n")
    FileUtils.chown('root', 'root', File.join(fake_cli_dir, name))
    FileUtils.chmod(0666, File.join(fake_cli_dir, name))
  end

  def run_pre_start
    Open3.capture3('/var/vcap/jobs/telemetry-collector/bin/pre-start')
  end

  def run_as_vcap
    command = '/var/vcap/jobs/telemetry-collector/bin/telemetry-collect-send /var/vcap/jobs/telemetry-collector/config/collect.yml'
    Open3.capture3('su', 'vcap', '-s', '/bin/bash', '-c', command)
  end

  def owner_and_mode(path)
    stat = File.stat(path)
    [Etc.getpwuid(stat.uid).name, Etc.getgrgid(stat.gid).name, format('%o', stat.mode & 0o777)]
  end

  def log_lines(path)
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  it 'fresh success log is vcap:vcap 644 and cron as vcap appends' do
    set_control('tar-count', 3)
    set_control('send-mode', 'ok')
    expect(File.exist?(send_success_log)).to be(false)

    _stdout, stderr, status = run_pre_start
    expect(status.exitstatus).to eq(0), stderr
    expect(owner_and_mode(send_success_log)).to eq(['vcap', 'vcap', '644'])
    startup_line_count = log_lines(send_success_log).length

    _stdout, cron_stderr, cron_status = run_as_vcap
    expect(cron_status.exitstatus).to eq(0), cron_stderr
    expect(cron_stderr).not_to include('Permission denied', 'WARNING: could not write to')
    expect(File.readlines(sends_path).length).to be >= 6
    scheduled_lines = log_lines(send_success_log).count do |line|
      line.include?('Telemetry sent successfully during scheduled run')
    end
    expect(log_lines(send_success_log).length - startup_line_count).to be >= 3
    expect(scheduled_lines).to be >= 3
  end

  it 'fresh failure log is vcap:vcap 644 and cron as vcap appends' do
    set_control('tar-count', 3)
    set_control('send-mode', 'fail')

    _stdout, stderr, status = run_pre_start
    expect(status.exitstatus).to eq(0), stderr
    expect(owner_and_mode(send_failure_log)).to eq(['vcap', 'vcap', '644'])
    lines_before_cron = log_lines(send_failure_log).length

    _stdout, cron_stderr, cron_status = run_as_vcap
    expect(cron_status.exitstatus).to eq(0), cron_stderr
    expect(cron_stderr).not_to include('Permission denied', 'WARNING: could not write to')
    expect(log_lines(send_failure_log).length - lines_before_cron).to eq(3)
  end

  it 'existing root-owned 0644 logs are vcap:vcap after pre-start' do
    File.write(send_success_log, "existing success\n")
    File.write(send_failure_log, "existing failure\n")
    FileUtils.chown('root', 'root', [send_success_log, send_failure_log])
    FileUtils.chmod(0644, [send_success_log, send_failure_log])
    set_control('tar-count', 1)
    set_control('send-mode', 'ok')

    _stdout, stderr, status = run_pre_start
    expect(status.exitstatus).to eq(0), stderr
    expect(owner_and_mode(send_success_log)).to eq(['vcap', 'vcap', '644'])
    expect(owner_and_mode(send_failure_log)).to eq(['vcap', 'vcap', '644'])
  end

  it 'pre-start does not change log mode' do
    set_control('tar-count', 2)
    set_control('send-mode', 'ok')
    _stdout, first_stderr, first_status = run_pre_start
    expect(first_status.exitstatus).to eq(0), first_stderr

    set_control('send-mode', 'fail')
    _stdout, second_stderr, second_status = run_pre_start
    expect(second_status.exitstatus).to eq(0), second_stderr
    expect(owner_and_mode(send_success_log)).to eq(['vcap', 'vcap', '644'])
    expect(owner_and_mode(send_failure_log)).to eq(['vcap', 'vcap', '644'])
  end

  it 'pre-start still installs cron and reports a collect failure' do
    set_control('collect-mode', 'ok')
    set_control('send-mode', 'ok')
    _stdout, success_stderr, success_status = run_pre_start
    expect(success_status.exitstatus).to eq(0), success_stderr
    expect(File.exist?('/etc/cron.d/telemetry-collector-cron')).to be(true)

    build_layout
    set_control('collect-mode', 'fail')
    _stdout, failure_stderr, failure_status = run_pre_start
    expect(failure_status.exitstatus).to eq(3)
    expect(failure_stderr).to include('ERROR: telemetry-collect-send failed with exit code 3')
    expect(File.exist?('/etc/cron.d/telemetry-collector-cron')).to be(false)
    expect(failure_stderr).not_to include('WARNING: could not chown')
  end

  it 'vcap run with root-owned log warns and sends all 3 tars' do
    set_control('tar-count', 3)
    set_control('send-mode', 'ok')
    File.write(send_success_log, "existing success\n")
    FileUtils.chown('root', 'root', send_success_log)
    FileUtils.chmod(0644, send_success_log)
    FileUtils.chown_R('vcap', 'vcap', '/var/vcap/jobs/telemetry-collector/config')
    FileUtils.mkdir_p('/var/vcap/data/tmp/telemetry-collector')
    FileUtils.chown('vcap', 'vcap', '/var/vcap/data/tmp/telemetry-collector')
    FileUtils.chmod(0700, '/var/vcap/data/tmp/telemetry-collector')

    _stdout, stderr, status = run_as_vcap
    expect(File.readlines(sends_path).length).to be >= 3
    expect(status.exitstatus).to eq(0), stderr
    expect(stderr).to include("WARNING: could not write to #{send_success_log}")
  end
end
