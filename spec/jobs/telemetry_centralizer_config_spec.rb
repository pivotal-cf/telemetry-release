require 'spec_helper'

describe 'telemetry-centralizer config.erb' do
  let(:template_content) do
    File.read(File.join(__dir__, '../../jobs/telemetry-centralizer/templates/config.erb'))
  end

  let(:default_properties) do
    {
      'port' => 24_224,
      'flush_interval' => 3600,
      'audit_mode' => false,
      'telemetry' => {
        'env_type' => 'development',
        'foundation_nickname' => 'test-foundation',
        'iaas_type' => 'vsphere',
        'foundation_id' => 'p-bosh-abc123',
        'data_collection_multi_select_options' => [],
        'proxy_settings' => {
          'no_proxy' => '',
          'http_proxy' => '',
          'https_proxy' => '',
          'proxy_username' => '',
          'proxy_password' => '',
          'proxy_domain' => ''
        }
      }
    }
  end

  describe 'ERB rendering' do
    it 'compiles successfully with default properties' do
      expect { compile_erb_template(template_content, default_properties) }.not_to raise_error
    end

    it 'renders the forward input source on the configured port' do
      output = compile_erb_template(template_content, default_properties)
      expect(output).to include('@type forward')
      expect(output).to include('port 24224')
    end

    it 'renders record_transformer fields correctly' do
      output = compile_erb_template(template_content, default_properties)
      expect(output).to include('telemetry-env-type development')
      expect(output).to include('telemetry-foundation-nickname test-foundation')
      expect(output).to include('telemetry-iaas-type vsphere')
      expect(output).to include('telemetry-foundation-id p-bosh-abc123')
    end

    it 'omits foundation-nickname when property is not set' do
      props = default_properties.dup
      props['telemetry'] = props['telemetry'].dup
      props['telemetry'].delete('foundation_nickname')
      output = compile_erb_template(template_content, props)
      expect(output).not_to include('telemetry-foundation-nickname')
    end

    it 'uses send-batch command when SPNEGO is not configured' do
      output = compile_erb_template(template_content, default_properties)
      expect(output).to include('command /var/vcap/jobs/telemetry-centralizer/bin/send-batch <')
      expect(output).not_to include('spnego-curl.sh')
    end

    it 'uses spnego-curl.sh when all SPNEGO credentials are provided' do
      props = default_properties.dup
      props['telemetry'] = props['telemetry'].dup
      props['telemetry']['proxy_settings'] = {
        'no_proxy' => '',
        'http_proxy' => 'http://proxy:8080',
        'https_proxy' => 'https://proxy:8080',
        'proxy_username' => 'user',
        'proxy_password' => 'pass',
        'proxy_domain' => 'EXAMPLE.COM'
      }
      output = compile_erb_template(template_content, props)
      expect(output).to include('spnego-curl.sh')
      expect(output).not_to include('curl -s -K')
    end

    it 'uses tee /dev/null when only operational data is selected' do
      props = default_properties.dup
      props['telemetry'] = props['telemetry'].dup
      props['telemetry']['data_collection_multi_select_options'] = ['operational_data']
      output = compile_erb_template(template_content, props)
      expect(output).to include('command tee /dev/null')
    end

    it 'uses audit log when audit_mode is enabled' do
      props = default_properties.dup
      props['audit_mode'] = true
      output = compile_erb_template(template_content, props)
      expect(output).to include('tee -a -p /var/vcap/sys/log/telemetry-centralizer/audit.log')
    end

    it 'renders bounded buffer and secondary in send mode' do
      spnego_properties = Marshal.load(Marshal.dump(default_properties))
      spnego_properties['telemetry']['proxy_settings'].merge!(
        'http_proxy' => 'http://proxy:8080',
        'https_proxy' => 'https://proxy:8080',
        'proxy_username' => 'user',
        'proxy_password' => 'pass',
        'proxy_domain' => 'EXAMPLE.COM'
      )
      outputs = [default_properties, spnego_properties].map do |props|
        compile_erb_template(template_content, props)
      end

      expected_settings = [
        'delayed_commit_timeout 390s',
        'total_limit_size 256MB',
        'overflow_action drop_oldest_chunk',
        'retry_timeout 72h',
        'retry_max_interval 5m',
        'retry_secondary_threshold 0.99',
        'evacuate_limit_size 0'
      ]
      senders = %w[send-batch spnego-curl.sh]
      aggregate_failures do
        outputs.zip(senders).each do |output, sender|
          # Check where each line sits, not only that it is somewhere in the file.
          exec_store = output[%r{<store>\s*@type exec\b.*?</store>}m]
          expect(exec_store).not_to be_nil
          buffer = exec_store[%r{<buffer>.*?</buffer>}m]
          secondary = exec_store[%r{<secondary>.*?</secondary>}m]
          store_level = exec_store.sub(buffer, '').sub(secondary, '')
          store_lines = store_level.lines.map(&:strip)

          expected_settings.each { |setting| expect(buffer.lines.map(&:strip)).to include(setting) }
          expect(secondary.lines.map(&:strip)).to include('@type exec')
          expect(secondary.lines.map(&:strip)).to include('command /var/vcap/jobs/telemetry-centralizer/bin/log-expired-batch <')
          expect(store_lines).to include("command /var/vcap/jobs/telemetry-centralizer/bin/#{sender} <")
          expect(store_lines).to include('command_timeout 360s')
          expect(store_level).not_to include('retry_timeout')
          expect(buffer).not_to include('command')
        end
      end
    end

    it 'keeps audit and operational-data-only buffer unchanged' do
      operational_properties = Marshal.load(Marshal.dump(default_properties))
      operational_properties['telemetry']['data_collection_multi_select_options'] = ['operational_data']
      audit_properties = default_properties.merge('audit_mode' => true)
      settings = [
        'total_limit_size 256MB',
        'overflow_action drop_oldest_chunk',
        'retry_timeout 72h',
        'retry_max_interval 5m',
        'retry_secondary_threshold 0.99',
        'evacuate_limit_size 0'
      ]
      unchanged_buffer = [
        '<buffer>',
        '@type file',
        'path /var/vcap/data/telemetry-centralizer/tmp/output-buffer',
        'flush_interval 3600s',
        'chunk_limit_size 100KB',
        '</buffer>'
      ]

      [operational_properties, audit_properties].each do |props|
        output = compile_erb_template(template_content, props)
        settings.each { |setting| expect(output).not_to include(setting) }
        expect(output).not_to include('<secondary>')
        expect(output).not_to include('command_timeout')
        expect(output).not_to include('delayed_commit_timeout')
        buffer = output.match(%r{<buffer>(.*?)</buffer>}m)[0]
        expect(buffer.lines.map(&:strip)).to eq(unchanged_buffer)
      end
    end

    it 'send command has no proxy values' do
      props = Marshal.load(Marshal.dump(default_properties))
      props['telemetry']['proxy_settings'].merge!(
        'no_proxy' => 'internal.example',
        'http_proxy' => 'http://proxy:8080',
        'https_proxy' => 'https://proxy:8080'
      )
      output = compile_erb_template(template_content, props)
      exec_store = output.match(%r{<store>\s*@type exec(.*?)</store>}m)[1]
      command_line = exec_store.lines.find { |line| line.include?('command ') }.strip

      expect(command_line).to eq('command /var/vcap/jobs/telemetry-centralizer/bin/send-batch <')
      expect(command_line).not_to include('proxy=')
      buffer = exec_store.match(%r{<buffer>(.*?)</buffer>}m)[0]
      expect(buffer).to include('delayed_commit_timeout 390s')
      expect(exec_store.lines.map(&:strip)).to include('command_timeout 360s')
      expect(exec_store.index('command_timeout')).to be < exec_store.index('<buffer>')
    end

    it 'renders the flush interval from properties' do
      props = default_properties.dup
      props['flush_interval'] = 1800
      output = compile_erb_template(template_content, props)
      expect(output).to include('flush_interval 1800s')
    end
  end

  describe 'TLS configuration' do
    let(:rendered_config) { compile_erb_template(template_content, default_properties) }

    let(:transport_block) do
      match = rendered_config.match(%r{<transport tls>(.+?)</transport>}m)
      expect(match).not_to be_nil, 'No <transport tls> block found in rendered config'
      match[1]
    end

    # Ordered low-to-high so index comparison gives us version ordering for free.
    tls_versions_ascending = %w[TLS1_1 TLS1_2 TLS1_3]

    it 'includes a transport tls block' do
      expect(rendered_config).to include('<transport tls>')
    end

    it 'sets min_version to TLS1_2' do
      expect(transport_block).to match(/min_version\s+TLS1_2/)
    end

    it 'sets max_version to TLS1_3' do
      expect(transport_block).to match(/max_version\s+TLS1_3/)
    end

    it 'always pairs min_version with max_version' do
      has_min = transport_block.match?(/min_version\s+\S+/)
      has_max = transport_block.match?(/max_version\s+\S+/)
      expect(has_min).to eq(has_max),
                         'min_version and max_version must both be present or both absent in ' \
                         '<transport tls>. Fluentd >= 1.19 raises ConfigError if only one is set.'
    end

    it 'sets max_version >= min_version' do
      min_str = transport_block[/min_version\s+(\S+)/, 1]
      max_str = transport_block[/max_version\s+(\S+)/, 1]
      next unless min_str && max_str

      min_idx = tls_versions_ascending.index(min_str)
      max_idx = tls_versions_ascending.index(max_str)

      expect(min_idx).not_to be_nil, "Unknown min_version '#{min_str}'"
      expect(max_idx).not_to be_nil, "Unknown max_version '#{max_str}'"
      expect(max_idx).to be >= min_idx,
                         "max_version (#{max_str}) must be >= min_version (#{min_str})"
    end

    it 'restricts ciphers to ECDHE+AESGCM' do
      expect(transport_block).to match(/ciphers\s+ECDHE\+AESGCM/)
    end

    it 'enables client certificate authentication' do
      expect(transport_block).to include('client_cert_auth true')
    end

    it 'references the correct certificate paths' do
      expect(transport_block).to include('cert_path /var/vcap/jobs/telemetry-centralizer/config/cert.pem')
      expect(transport_block).to include('private_key_path /var/vcap/jobs/telemetry-centralizer/config/private_key.pem')
      expect(transport_block).to include('ca_path /var/vcap/jobs/telemetry-centralizer/config/ca_cert.pem')
    end
  end

  describe 'Fluentd TLS runtime validation', if: fluentd_available? do
    it 'accepts the TLS version combination used in the template' do
      rendered = compile_erb_template(template_content, default_properties)
      min_str = rendered[/min_version\s+(\S+)/, 1]
      max_str = rendered[/max_version\s+(\S+)/, 1]

      expect(min_str).not_to be_nil, 'min_version not found in rendered config'
      expect(max_str).not_to be_nil, 'max_version not found in rendered config — ' \
                                     'Fluentd >= 1.19 requires max_version when min_version is set'

      min_sym = min_str.to_sym
      max_sym = max_str.to_sym

      expect(Fluent::TLS::SUPPORTED_VERSIONS).to include(min_sym),
                                                 "min_version '#{min_str}' is not a valid Fluentd TLS version"
      expect(Fluent::TLS::SUPPORTED_VERSIONS).to include(max_sym),
                                                 "max_version '#{max_str}' is not a valid Fluentd TLS version"

      ctx = OpenSSL::SSL::SSLContext.new
      expect do
        Fluent::TLS.set_version_to_context(ctx, nil, min_sym, max_sym)
      end.not_to raise_error
    end

    it 'would reject min_version without max_version' do
      ctx = OpenSSL::SSL::SSLContext.new
      expect do
        Fluent::TLS.set_version_to_context(ctx, nil, :TLSv1_2, nil)
      end.to raise_error(Fluent::ConfigError, /must set max_version together/)
    end
  end
end
