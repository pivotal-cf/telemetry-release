require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'open3'
require 'socket'
require 'json'

if fluentd_available?
  RSpec.describe 'Telemetry Centralizer Buffer Integration' do
    def free_port
      socket = TCPServer.new('127.0.0.1', 0)
      socket.addr[1]
    ensure
      socket&.close
    end

    def wait_until(timeout: 15)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      loop do
        return if yield

        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          log = @current_log_path && File.file?(@current_log_path) ? File.read(@current_log_path) : ''
          files = @current_dir ? Dir.glob(File.join(@current_dir, '**', '*')).select { |path| File.file?(path) } : []
          relevant_log = log.lines.grep(/secondary|retry|expired|dropping oldest|buffer overflow|command exits|listening port/)
          raise "condition was not met before timeout; relevant log:\n#{relevant_log.join}files: #{files.inspect}"
        end

        sleep 0.1
      end
    end

    def write_config(dir, port:, total_limit_size:, retry_timeout: '10s', retry_max_interval: '1s', flush_thread_count: 1,
                     queued_chunks_limit_size: flush_thread_count)
      stub = File.join(dir, 'fail-send.sh')
      File.write(stub, "#!/bin/sh\ncat >/dev/null\nexit 1\n")
      FileUtils.chmod(0o755, stub)
      secondary_path = File.join(__dir__, '../../jobs/telemetry-centralizer/templates/log-expired-batch.sh.erb')
      secondary = compile_erb_template(File.read(secondary_path), {})
      secondary_command = File.join(dir, 'log-expired-batch')
      File.write(secondary_command, secondary)
      FileUtils.chmod(0o755, secondary_command)

      config = <<~CONFIG
        <system>
          root_dir #{File.join(dir, 'root')}
        </system>
        <source>
          @type forward
          bind 127.0.0.1
          port #{port}
        </source>
        <match centralizer.**>
          @type exec
          command #{stub} <
          <format>
            @type json
          </format>
          <buffer>
            @type file
            path #{File.join(dir, 'buffer', 'chunk')}
            total_limit_size #{total_limit_size}
            chunk_limit_size 1KB
            overflow_action drop_oldest_chunk
            retry_timeout #{retry_timeout}
            retry_max_interval #{retry_max_interval}
            retry_secondary_threshold 0.99
            evacuate_limit_size 0
            flush_interval 1s
            flush_mode interval
            flush_thread_count #{flush_thread_count}
            queued_chunks_limit_size #{queued_chunks_limit_size}
          </buffer>
          <secondary>
            @type exec
            command #{secondary_command} <
            <format>
              @type json
            </format>
          </secondary>
        </match>
      CONFIG
      config_path = File.join(dir, 'fluent.conf')
      File.write(config_path, config)
      config_path
    end

    def port_accepting?(port)
      TCPSocket.new('127.0.0.1', port).close
      true
    rescue Errno::ECONNREFUSED
      false
    end

    # Each start writes to its own log, so a "listening" line from an earlier
    # process cannot satisfy the readiness check of a later one.
    def start_fluentd(dir, port:, total_limit_size:, retry_timeout: '10s', retry_max_interval: '1s', flush_thread_count: 1,
                      queued_chunks_limit_size: flush_thread_count)
      config_path = write_config(dir, port: port, total_limit_size: total_limit_size, retry_timeout: retry_timeout,
                                      retry_max_interval: retry_max_interval, flush_thread_count: flush_thread_count,
                                      queued_chunks_limit_size: queued_chunks_limit_size)
      @start_count = (@start_count || 0) + 1
      log_path = File.join(dir, "fluentd-#{@start_count}.log")
      @current_log_path = log_path
      @current_dir = dir
      pid = Process.spawn('bundle', 'exec', 'fluentd', '-c', config_path, out: [log_path, 'w'], err: %i[child out])
      begin
        wait_until do
          !process_running?(pid) ||
            (File.file?(log_path) && File.read(log_path).include?('listening') && port_accepting?(port))
        end
        raise "fluentd exited during startup:\n#{File.read(log_path)}" unless process_running?(pid)
      rescue StandardError
        stop_fluentd({ pid: pid })
        raise
      end

      { pid: pid, log_path: log_path, port: port }
    end

    def process_running?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    end

    def stop_fluentd(process)
      return unless process

      Process.kill('TERM', process[:pid]) if process_running?(process[:pid])
      Process.wait(process[:pid])
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end

    def send_records(port, count:, payload_size: 700)
      records = count.times.map do |index|
        "#{{ 'index' => index, 'payload' => 'x' * payload_size }.to_json}\n"
      end.join
      stdout, stderr, status = Open3.capture3('bundle', 'exec', 'fluent-cat', '-h', '127.0.0.1', '-p', port.to_s,
                                              'centralizer.test', stdin_data: records)
      raise "fluent-cat failed: #{stdout}#{stderr}" unless status.success?
    end

    def chunk_files(dir)
      Dir.glob(File.join(dir, 'buffer', 'chunk', '*.log'))
    end

    def queued_chunk_files(dir)
      Dir.glob(File.join(dir, 'buffer', 'chunk', 'buffer.q*.log'))
    end

    def buffer_size(dir)
      chunk_files(dir).sum { |path| File.size(path) }
    rescue Errno::ENOENT
      retry
    end

    it 'drops oldest chunk on overflow' do
      Dir.mktmpdir('centralizer-overflow') do |dir|
        process = nil
        begin
          process = start_fluentd(dir, port: free_port, total_limit_size: '4KB', retry_timeout: '60s',
                                       retry_max_interval: '60s', flush_thread_count: 0, queued_chunks_limit_size: 12)
          appeared_chunk_ids = []
          while buffer_size(dir) < 2_500
            queued_ids_before_send = queued_chunk_files(dir).map do |path|
              File.basename(path)[/^buffer\.q(.+)\.log$/, 1]
            end
            queued_before_send = queued_ids_before_send.length
            send_records(process[:port], count: 1)
            wait_until do
              queued_chunk_files(dir).length == queued_before_send + 1
            end
            queued_chunk_files(dir).each do |path|
              chunk_id = File.basename(path)[/^buffer\.q(.+)\.log$/, 1]
              appeared_chunk_ids << chunk_id unless queued_ids_before_send.include?(chunk_id)
            end
          end
          oldest_chunk_id = appeared_chunk_ids.first
          expect(buffer_size(dir)).to be < 4 * 1024
          expect(File.read(process[:log_path])).not_to include('dropping oldest chunk')

          send_records(process[:port], count: 4)
          wait_until(timeout: 20) do
            chunk_files(dir).length >= 2 && File.read(process[:log_path]).include?('dropping oldest chunk')
          end
          drop_line = File.read(process[:log_path]).lines.find { |line| line.include?('dropping oldest chunk') }
          expect(drop_line).to match(/warn.*dropping oldest chunk/i)
          dropped_id = drop_line[/chunk_id="([^"]+)"/, 1]
          expect(dropped_id).to eq(oldest_chunk_id)
          # Fluentd logs the warning before it purges the chunk, so wait for the file to go.
          dropped_glob = File.join(dir, 'buffer', 'chunk', "buffer.q#{dropped_id}.log")
          wait_until { Dir.glob(dropped_glob).empty? }
          expect(Dir.glob(dropped_glob)).to be_empty
          expect(chunk_files(dir).length).to be < 12
        ensure
          stop_fluentd(process)
        end
      end
    end

    it 'logs expired chunk through secondary' do
      Dir.mktmpdir('centralizer-expired') do |dir|
        process = nil
        begin
          process = start_fluentd(dir, port: free_port, total_limit_size: '4KB')
          send_records(process[:port], count: 1, payload_size: 100)
          # retry_timeout is 10s, so the drop is due at about 9.9s. 40s leaves room for a busy machine.
          wait_until(timeout: 40) do
            File.read(process[:log_path]).scan('telemetry-centralizer send-batch: result=drop reason=retry-timeout').length == 1 &&
              chunk_files(dir).empty?
          end
          log = File.read(process[:log_path])
          expect(log.scan('telemetry-centralizer send-batch: result=drop reason=retry-timeout').length).to eq(1)
          expect(chunk_files(dir)).to be_empty
          expect(Dir.glob(File.join(dir, '**', '*{backup,recovery}*'), File::FNM_EXTGLOB)).to be_empty
          # Fluentd writes backup and evacuated chunks under root_dir.
          expect(Dir.glob(File.join(dir, 'root', '**', '*')).select { |path| File.file?(path) }).to be_empty
        ensure
          stop_fluentd(process)
        end
      end
    end

    it 'starts with buffer already over the cap' do
      Dir.mktmpdir('centralizer-over-cap') do |dir|
        first = second = nil
        begin
          port = free_port
          first = start_fluentd(dir, port: port, total_limit_size: '64KB', retry_timeout: '60s')
          send_records(port, count: 8)
          wait_until { chunk_files(dir).length >= 5 }
          stop_fluentd(first)
          first = nil

          second = start_fluentd(dir, port: port, total_limit_size: '4KB', retry_timeout: '60s')
          start_size = buffer_size(dir)
          send_records(port, count: 3)
          wait_until { buffer_size(dir) < start_size }
          expect(process_running?(second[:pid])).to be(true)
          expect(buffer_size(dir)).to be < start_size
        ensure
          stop_fluentd(second)
          stop_fluentd(first)
        end
      end
    end
  end
else
  RSpec.describe 'Telemetry Centralizer Buffer Integration' do
    it 'requires fluentd' do
      skip 'fluentd is not available'
    end
  end
end
