require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'open3'
require 'socket'

describe 'telemetry centralizer send-batch' do
  let(:template_path) do
    File.join(__dir__, '../../jobs/telemetry-centralizer/templates/send-batch.sh.erb')
  end

  def with_server(response:, hold: false, captured_body: nil)
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    thread = Thread.new do
      socket = server.accept
      headers = {}
      loop do
        line = socket.gets
        break if line.nil? || line == "\r\n"

        name, value = line.split(':', 2)
        headers[name.downcase] = value.strip if value
      end
      body = socket.read(headers.fetch('content-length', '0').to_i)
      captured_body << body if captured_body
      sleep 3 if hold
      socket.write(response) unless socket.closed?
      socket.close
    rescue IOError, Errno::EPIPE
      nil
    ensure
      server.close
    end
    yield port
  ensure
    begin
      server.close
    rescue StandardError
      nil
    end
    thread&.join(4)
  end

  def run_script(dir, endpoint:, args: [], proxy_settings: {}, body: 'batch-secret-body', curl_stub: nil)
    config_path = File.join(dir, 'curl_config')
    config = <<~CONFIG
      header = "Authorization: Bearer test-api-key"
      header = "Content-Type: application/x-telemetry-json-batch"
      user-agent = "TelemetryCentralizer/test"
      request = "POST"
      data = "@-"
      url = "#{endpoint}"
      http1.1
    CONFIG
    File.write(config_path, config)

    properties = { 'telemetry' => { 'proxy_settings' => {
      'no_proxy' => proxy_settings.fetch(:no_proxy, ''),
      'http_proxy' => proxy_settings.fetch(:http_proxy, ''),
      'https_proxy' => proxy_settings.fetch(:https_proxy, '')
    } } }
    script = compile_erb_template(File.read(template_path), properties)
             .gsub('/var/vcap/jobs/telemetry-centralizer/config/curl_config', config_path)
             .gsub('--max-time 300', '--max-time 2')
    bin_dir = File.join(dir, 'bin')
    FileUtils.mkdir_p(bin_dir)
    if curl_stub
      curl_path = File.join(bin_dir, 'curl')
      File.write(curl_path, curl_stub)
      FileUtils.chmod(0o755, curl_path)
    end
    script_path = File.join(dir, 'send-batch')
    File.write(script_path, script)
    FileUtils.chmod(0o755, script_path)
    env = { 'PATH' => "#{bin_dir}:#{ENV.fetch('PATH')}", 'http_proxy' => nil,
            'https_proxy' => nil, 'no_proxy' => nil, 'HTTP_PROXY' => nil,
            'HTTPS_PROXY' => nil, 'ALL_PROXY' => nil, 'all_proxy' => nil }
    stdout, stderr, status = Open3.capture3(env, 'bash', script_path, *args, stdin_data: body)
    { stdout: stdout, stderr: stderr, status: status.exitstatus }
  end

  def response(code, headers = '', body: 'batch-secret-body response-secret-token')
    "HTTP/1.1 #{code} Test\r\n#{headers}Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
  end

  def expect_no_secrets(result, endpoint:, proxy_settings: {}, body: 'batch-secret-body')
    secrets = ['test-api-key', 'endpoint-secret', 'response-secret-token', endpoint, body]
    secrets.concat(proxy_settings.values.compact.reject(&:empty?))
    [result[:stdout], result[:stderr]].each do |output|
      secrets.each { |secret| expect(output).not_to include(secret) }
    end
  end

  def expect_log(stderr, result:, reason:, http_code:, http_connect: '000', curl_exit: 0)
    expect(stderr).to eq("telemetry-centralizer send-batch: result=#{result} reason=#{reason} " \
                         "http_code=#{http_code} http_connect=#{http_connect} curl_exit=#{curl_exit}\n")
  end

  it 'exits 0 on 200 and 201' do
    [200, 201].each do |code|
      request_body = []
      with_server(response: response(code), captured_body: request_body) do |port|
        Dir.mktmpdir do |dir|
          endpoint = "http://127.0.0.1:#{port}/endpoint-secret/batch"
          result = run_script(dir, endpoint: endpoint)
          expect(result[:status]).to eq(0)
          expect(result[:stdout]).to eq('')
          expect(result[:stderr]).to eq('')
          expect(request_body).to eq(['batch-secret-body'])
          expect_no_secrets(result, endpoint: endpoint)
        end
      end
    end
  end

  it 'drops and logs other 4xx' do
    [400, 401, 403].each do |code|
      with_server(response: response(code)) do |port|
        Dir.mktmpdir do |dir|
          endpoint = "http://127.0.0.1:#{port}/endpoint-secret/batch"
          result = run_script(dir, endpoint: endpoint)
          expect(result[:status]).to eq(0)
          expect_log(result[:stderr], result: 'drop', reason: 'rejected', http_code: code)
          expect_no_secrets(result, endpoint: endpoint)
        end
      end
    end
  end

  it 'retries 408 and 429' do
    [408, 429].each do |code|
      with_server(response: response(code)) do |port|
        Dir.mktmpdir do |dir|
          endpoint = "http://127.0.0.1:#{port}/endpoint-secret/batch"
          result = run_script(dir, endpoint: endpoint)
          expect(result[:status]).to eq(1)
          expect_log(result[:stderr], result: 'retry', reason: 'retry-later', http_code: code)
          expect_no_secrets(result, endpoint: endpoint)
        end
      end
    end
  end

  it 'retries 5xx' do
    [500, 503].each do |code|
      with_server(response: response(code)) do |port|
        Dir.mktmpdir do |dir|
          endpoint = "http://127.0.0.1:#{port}/endpoint-secret/batch"
          result = run_script(dir, endpoint: endpoint)
          expect(result[:status]).to eq(1)
          expect_log(result[:stderr], result: 'retry', reason: 'server-error', http_code: code)
          expect_no_secrets(result, endpoint: endpoint)
        end
      end
    end
  end

  it 'retries on timeout and connection refused' do
    with_server(response: response(200), hold: true) do |port|
      Dir.mktmpdir do |dir|
        endpoint = "http://127.0.0.1:#{port}/endpoint-secret/batch"
        result = run_script(dir, endpoint: endpoint)
        expect(result[:status]).to eq(1)
        expect_log(result[:stderr], result: 'retry', reason: 'send-failed', http_code: '000', curl_exit: 28)
        expect_no_secrets(result, endpoint: endpoint)
      end
    end
    socket = TCPServer.new('127.0.0.1', 0)
    port = socket.addr[1]
    socket.close
    Dir.mktmpdir do |dir|
      endpoint = "http://127.0.0.1:#{port}/endpoint-secret/batch"
      result = run_script(dir, endpoint: endpoint)
      expect(result[:status]).to eq(1)
      expect_log(result[:stderr], result: 'retry', reason: 'send-failed', http_code: '000', curl_exit: 7)
      expect_no_secrets(result, endpoint: endpoint)
    end
  end

  it 'drops and logs 3xx without following' do
    target = TCPServer.new('127.0.0.1', 0)
    target_port = target.addr[1]
    begin
      with_server(response: response(302, "Location: http://127.0.0.1:#{target_port}/endpoint-secret/target\r\n")) do |port|
        Dir.mktmpdir do |dir|
          endpoint = "http://127.0.0.1:#{port}/endpoint-secret/batch"
          result = run_script(dir, endpoint: endpoint)
          expect(result[:status]).to eq(0)
          expect_log(result[:stderr], result: 'drop', reason: 'redirect-not-followed', http_code: 302)
          expect_no_secrets(result, endpoint: endpoint)
        end
      end
      expect(target.accept_nonblock(exception: false)).to eq(:wait_readable)
    ensure
      target.close
    end
  end

  it 'drops on proxy CONNECT 407' do
    with_server(response: "HTTP/1.1 407 Proxy Authentication Required\r\n\r\n") do |port|
      Dir.mktmpdir do |dir|
        endpoint = 'https://endpoint-secret.invalid/batch'
        proxy_settings = { https_proxy: "http://user:proxy-secret@127.0.0.1:#{port}" }
        result = run_script(dir, endpoint: endpoint, proxy_settings: proxy_settings)
        expect(result[:status]).to eq(0)
        # curl's exit code for a rejected CONNECT depends on its version: 56 on 8.7 to 8.14, 7 on 8.18.
        expect(result[:stderr]).to match(
          /\Atelemetry-centralizer send-batch: result=drop reason=proxy-rejected http_code=000 http_connect=407 curl_exit=[1-9]\d*\n\z/
        )
        expect_no_secrets(result, endpoint: endpoint, proxy_settings: proxy_settings)
        expect(result[:stdout]).not_to include('proxy-secret')
        expect(result[:stderr]).not_to include('proxy-secret')
      end
    end
  end

  it 'never logs api key, url, proxy, or body' do
    with_server(response: response(500)) do |port|
      Dir.mktmpdir do |dir|
        endpoint = "http://127.0.0.1:#{port}/endpoint-secret/batch"
        result = run_script(dir, endpoint: endpoint)
        expect(result[:status]).to eq(1)
        expect_log(result[:stderr], result: 'retry', reason: 'server-error', http_code: 500)
        expect_no_secrets(result, endpoint: endpoint)
      end
    end
  end

  it 'negotiate does not export proxy env' do
    Dir.mktmpdir do |dir|
      curl_env_path = File.join(dir, 'curl-env')
      stub = "#!/bin/sh\nprintf '%s|%s|%s|%s' \"${http_proxy-unset}\" \"${https_proxy-unset}\" \"${no_proxy-unset}\" \"$*\" > '#{curl_env_path}'\nprintf '200 000'\n"
      run_script(dir, endpoint: 'http://example.invalid', args: ['--negotiate'],
                      proxy_settings: { http_proxy: 'http://proxy-secret', https_proxy: 'https://proxy-secret', no_proxy: 'private' },
                      curl_stub: stub)
      fields = File.read(curl_env_path).split('|', 4)
      expect(fields[0, 3]).to eq(%w[unset unset unset])
      expect(fields[3]).to end_with('--negotiate --proxy-negotiate')
    end
  end

  it 'rejects invalid options before calling curl' do
    Dir.mktmpdir do |dir|
      [['--bad'], ['--negotiate', '--negotiate']].each_with_index do |args, index|
        marker_path = File.join(dir, "curl-called-#{index}")
        stub = "#!/bin/sh\nprintf called > '#{marker_path}'\nexit 99\n"
        endpoint = 'http://endpoint-secret.invalid/batch'
        result = run_script(dir, endpoint: endpoint, args: args, curl_stub: stub)
        expect(result[:status]).to eq(1)
        expect(result[:stdout]).to eq('')
        expect(result[:stderr]).to eq("usage: send-batch [--negotiate]\n")
        expect(File).not_to exist(marker_path)
        expect_no_secrets(result, endpoint: endpoint)
      end
    end
  end

  it 'stops after a successful send-batch call and returns its exit code' do
    spnego_template = File.read(File.join(__dir__, '../../jobs/telemetry-centralizer/templates/spnego-curl.sh.erb'))
    properties = { 'telemetry' => { 'proxy_settings' => {
      'proxy_username' => 'test-user',
      'proxy_password' => 'test-password',
      'proxy_domain' => 'TEST-DOMAIN'
    } } }
    batch = 'test-batch-input'

    [
      { klist_mode: 'renew', send_batch_exit: 0 },
      { klist_mode: 'renew', send_batch_exit: 1 },
      { klist_mode: 'valid', send_batch_exit: 0 },
      { klist_mode: 'valid', send_batch_exit: 1 }
    ].each do |scenario|
      Dir.mktmpdir do |dir|
        bin_dir = File.join(dir, 'bin')
        FileUtils.mkdir_p(bin_dir)
        send_batch_path = File.join(bin_dir, 'send-batch')
        args_path = File.join(dir, 'send-batch-args')
        calls_path = File.join(dir, 'send-batch-calls')
        stdin_path = File.join(dir, 'send-batch-stdin')
        kinit_path = File.join(dir, 'kinit-called')
        expected_password_path = File.join(dir, 'expected-password')
        actual_password_path = File.join(dir, 'actual-password')
        password_path = File.join(dir, 'password-file')
        ticket_path_capture = File.join(dir, 'ticket-path')
        File.write(File.join(bin_dir, 'send-batch'), <<~SH)
          #!/bin/sh
          printf 'called\n' >> '#{calls_path}'
          printf '%s\\n' "$@" > '#{args_path}'
          cat > '#{stdin_path}'
          exit "$SEND_BATCH_EXIT"
        SH
        File.write(File.join(bin_dir, 'mktemp'), <<~SH)
          #!/bin/sh
          : > "$PASSWORD_FILE_PATH"
          printf '%s\\n' "$PASSWORD_FILE_PATH"
        SH
        File.write(File.join(bin_dir, 'kinit'), <<~SH)
          #!/bin/sh
          : > '#{kinit_path}'
          cat > '#{actual_password_path}'
          printf '%s\\n' "$EXPECTED_PASSWORD" > '#{expected_password_path}'
          cmp -s '#{actual_password_path}' '#{expected_password_path}' || exit 1
          : > "$KRB5CCNAME"
          printf '%s\\n' "$KRB5CCNAME" > '#{ticket_path_capture}'
        SH
        File.write(File.join(bin_dir, 'klist'), <<~SH)
          #!/bin/sh
          if [ "$KLIST_MODE" = valid ] || [ -f "$KRB5CCNAME" ]; then
            : > "$KRB5CCNAME"
            printf '%s\\n' "$KRB5CCNAME" > '#{ticket_path_capture}'
            exit 0
          fi
          exit 1
        SH
        %w[send-batch mktemp kinit klist].each do |name|
          FileUtils.chmod(0o755, File.join(bin_dir, name))
        end

        compiled = compile_erb_template(spnego_template, properties)
                   .gsub('/var/vcap/jobs/telemetry-centralizer/bin/send-batch', send_batch_path)
        script_path = File.join(dir, 'spnego-curl')
        File.write(script_path, compiled)
        FileUtils.chmod(0o755, script_path)
        env = {
          'PATH' => "#{bin_dir}:#{ENV.fetch('PATH')}",
          'KLIST_MODE' => scenario[:klist_mode],
          'SEND_BATCH_EXIT' => scenario[:send_batch_exit].to_s,
          'PASSWORD_FILE_PATH' => password_path,
          'EXPECTED_PASSWORD' => properties.dig('telemetry', 'proxy_settings', 'proxy_password')
        }
        _stdout, _stderr, status = Open3.capture3(env, 'bash', script_path, stdin_data: batch)

        expect(status.exitstatus).to eq(scenario[:send_batch_exit])
        expect(File.read(calls_path).lines.count).to eq(1)
        expect(File.read(args_path)).to eq("--negotiate\n")
        expect(File.read(stdin_path)).to eq(batch)
        expect(File).not_to exist(kinit_path) if scenario[:klist_mode] == 'valid' && scenario[:send_batch_exit].zero?
        expect(File).not_to exist(password_path)
        expect(File).not_to exist(File.read(ticket_path_capture).strip)
      end
    end
  end

  it 'returns the send-batch exit code when credentials are absent' do
    spnego_template = File.read(File.join(__dir__, '../../jobs/telemetry-centralizer/templates/spnego-curl.sh.erb'))
    properties = { 'telemetry' => { 'proxy_settings' => {
      'proxy_username' => '', 'proxy_password' => '', 'proxy_domain' => ''
    } } }
    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, 'bin')
      FileUtils.mkdir_p(bin_dir)
      calls_path = File.join(dir, 'send-batch-calls')
      send_batch_path = File.join(bin_dir, 'send-batch')
      File.write(send_batch_path, "#!/bin/sh\nprintf called >> '#{calls_path}'\nexit 1\n")
      FileUtils.chmod(0o755, send_batch_path)
      compiled = compile_erb_template(spnego_template, properties)
                 .gsub('/var/vcap/jobs/telemetry-centralizer/bin/send-batch', send_batch_path)
      script_path = File.join(dir, 'spnego-curl')
      File.write(script_path, compiled)
      FileUtils.chmod(0o755, script_path)

      _stdout, _stderr, status = Open3.capture3({ 'PATH' => "#{bin_dir}:#{ENV.fetch('PATH')}" }, 'bash', script_path)

      expect(status.exitstatus).to eq(1)
      expect(File.read(calls_path)).to eq('called')
    end
  end

  it 'returns the send-batch exit code when cleanup fails' do
    spnego_template = File.read(File.join(__dir__, '../../jobs/telemetry-centralizer/templates/spnego-curl.sh.erb'))
    properties = { 'telemetry' => { 'proxy_settings' => {
      'proxy_username' => 'test-user',
      'proxy_password' => 'test-password',
      'proxy_domain' => 'TEST-DOMAIN'
    } } }

    Dir.mktmpdir do |dir|
      bin_dir = File.join(dir, 'bin')
      FileUtils.mkdir_p(bin_dir)
      send_batch_path = File.join(bin_dir, 'send-batch')
      expected_password_path = File.join(dir, 'expected-password')
      actual_password_path = File.join(dir, 'actual-password')
      ticket_cache_path = File.join(dir, 'ticket-cache')
      File.write(send_batch_path, "#!/bin/sh\ncat >/dev/null\nexit 0\n")
      File.write(File.join(bin_dir, 'mktemp'), "#!/bin/sh\n: > \"$PASSWORD_FILE_PATH\"\nprintf '%s\\n' \"$PASSWORD_FILE_PATH\"\n")
      File.write(File.join(bin_dir, 'kinit'), <<~SH)
        #!/bin/sh
        cat > '#{actual_password_path}'
        printf '%s\\n' "$EXPECTED_PASSWORD" > '#{expected_password_path}'
        cmp -s '#{actual_password_path}' '#{expected_password_path}' || exit 1
        : > "$KRB5CCNAME"
      SH
      File.write(File.join(bin_dir, 'klist'), "#!/bin/sh\n[ -f \"$KRB5CCNAME\" ] && exit 0\nexit 1\n")
      File.write(File.join(bin_dir, 'rm'), <<~SH)
        #!/bin/sh
        for path do
          case "$path" in
            #{ticket_cache_path}) exit 1 ;;
          esac
        done
        exec /bin/rm "$@"
      SH
      %w[send-batch mktemp kinit klist rm].each do |name|
        FileUtils.chmod(0o755, File.join(bin_dir, name))
      end

      compiled = compile_erb_template(spnego_template, properties)
                 .gsub('/var/vcap/jobs/telemetry-centralizer/bin/send-batch', send_batch_path)
                 .gsub('/tmp/krb5cc_centralizer_$$', ticket_cache_path)
      script_path = File.join(dir, 'spnego-curl')
      File.write(script_path, compiled)
      FileUtils.chmod(0o755, script_path)
      env = { 'PATH' => "#{bin_dir}:#{ENV.fetch('PATH')}", 'PASSWORD_FILE_PATH' => File.join(dir, 'password-file'),
              'EXPECTED_PASSWORD' => properties.dig('telemetry', 'proxy_settings', 'proxy_password') }
      _stdout, stderr, status = Open3.capture3(env, 'bash', script_path, stdin_data: 'test-batch-input')

      expect(status.exitstatus).to eq(0)
      expect(stderr).to include('telemetry-centralizer spnego: cleanup failed: ticket cache')
    end
  end
end
