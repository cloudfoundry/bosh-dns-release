require_relative 'shared_examples'

def render_monit(properties = {})
  job_dir = File.join(File.dirname(__FILE__), '../../jobs/bosh-dns')
  spec = YAML.safe_load(File.read(File.join(job_dir, 'spec')))
  Bosh::Template::Test::Template.new(spec, File.join(job_dir, 'monit')).render(properties)
end

def instance_spec_with_supervisor(supervisor)
  base = Bosh::Template::Test::InstanceSpec.new.to_h
  Struct.new(:hash) { def to_h = hash }.new(base.merge('supervisor' => supervisor))
end

describe 'bosh-dns' do
  let(:release) { Bosh::Template::Test::ReleaseDir.new(File.join(File.dirname(__FILE__), '../..')) }
  let(:job) { release.job('bosh-dns') }

  it_behaves_like 'common config.json'

  describe 'bin/is-system-resolver' do
    let(:template) { job.template('bin/is-system-resolver') }

    context 'on Jammy (override_nameserver: true)' do
      let(:rendered) { template.render({'override_nameserver' => true, 'configure_systemd_resolved' => false}) }

      it 'exits 0 so callers know to wait for bosh-dns' do
        expect(rendered).to include('exit 0')
      end
    end

    context 'on Noble (configure_systemd_resolved: true, override_nameserver: false)' do
      let(:rendered) { template.render({'override_nameserver' => false, 'configure_systemd_resolved' => true}) }

      it 'exits 0 so callers know to wait for bosh-dns to integrate with systemd-resolved' do
        expect(rendered).to include('exit 0')
      end
    end

    context 'when bosh-dns is installed but not acting as any kind of system resolver' do
      let(:rendered) { template.render({'override_nameserver' => false, 'configure_systemd_resolved' => false}) }

      it 'exits 1 so callers skip the wait' do
        expect(rendered).to include('exit 1')
      end
    end
  end

  describe 'bin/wait' do
    let(:template) { job.template('bin/wait') }

    context 'on Jammy (override_nameserver: true)' do
      let(:rendered) { template.render({'override_nameserver' => true, 'configure_systemd_resolved' => false}) }

      it 'checks bosh-dns directly and also via the system resolver' do
        expect(rendered.scan('bosh-dns-wait').length).to eq(2)
      end
    end

    context 'on Noble (configure_systemd_resolved: true, override_nameserver: false)' do
      let(:rendered) { template.render({'override_nameserver' => false, 'configure_systemd_resolved' => true}) }

      it 'checks bosh-dns directly and also via the system resolver' do
        expect(rendered.scan('bosh-dns-wait').length).to eq(2)
      end
    end

    context 'when bosh-dns is not the system resolver' do
      let(:rendered) { template.render({'override_nameserver' => false, 'configure_systemd_resolved' => false}) }

      it 'only checks bosh-dns directly' do
        expect(rendered.scan('bosh-dns-wait').length).to eq(1)
      end
    end
  end

  describe 'config/bpm.yml' do
    let(:template) { job.template('config/bpm.yml') }

    def render(properties = {})
      YAML.safe_load(template.render(properties))
    end

    def process_named(bpm, name)
      bpm.fetch('processes').find { |p| p['name'] == name }
    end

    context 'with default properties (health disabled)' do
      let(:bpm) { render({}) }

      it 'defines the bosh-dns process running the bosh-dns binary' do
        dns = process_named(bpm, 'bosh-dns')
        expect(dns).not_to be_nil
        expect(dns['executable']).to eq('/var/vcap/packages/bosh-dns/bin/bosh-dns')
      end

      it 'passes the absolute config path so the daemon does not depend on cwd' do
        dns = process_named(bpm, 'bosh-dns')
        expect(dns['args']).to eq(['--config', '/var/vcap/jobs/bosh-dns/config/config.json'])
      end

      it 'grants NET_BIND_SERVICE so it can bind :53 as vcap' do
        dns = process_named(bpm, 'bosh-dns')
        expect(dns['capabilities']).to include('NET_BIND_SERVICE')
      end

      it 'preserves the bosh-dns open_files limit of 65536' do
        dns = process_named(bpm, 'bosh-dns')
        expect(dns['limits']['open_files']).to eq(65536)
      end

      it 'does not define the health process when health is disabled' do
        expect(process_named(bpm, 'bosh-dns-health')).to be_nil
        expect(bpm.fetch('processes').length).to eq(1)
      end
    end

    context 'when health.enabled is true' do
      let(:bpm) { render({'health' => {'enabled' => true}}) }

      it 'defines the bosh-dns-health process with the absolute config arg' do
        health = process_named(bpm, 'bosh-dns-health')
        expect(health).not_to be_nil
        expect(health['executable']).to eq('/var/vcap/packages/bosh-dns/bin/bosh-dns-health')
        expect(health['args']).to eq(['/var/vcap/jobs/bosh-dns/config/health_server_config.json'])
      end

      it 'preserves the health server open_files limit of 4096' do
        health = process_named(bpm, 'bosh-dns-health')
        expect(health['limits']['open_files']).to eq(4096)
      end
    end

    context 'when supervised by bpm' do
      let(:spec) { instance_spec_with_supervisor('bpm') }
      let(:bpm) { YAML.safe_load(template.render({'override_nameserver' => false, 'health' => {'enabled' => true}}, spec: spec)) }

      it 'declares a ready_check on bosh-dns so dependents wait for DNS to answer' do
        dns = process_named(bpm, 'bosh-dns')
        expect(dns['ready_check']).to eq('executable' => '/var/vcap/jobs/bosh-dns/bin/ready_check')
        expect(dns['ready_timeout']).to eq('5m')
      end

      it 'does not declare a ready_check on bosh-dns-health' do
        expect(process_named(bpm, 'bosh-dns-health')).not_to have_key('ready_check')
      end
    end

    context 'when supervised by monit' do
      it 'does not render ready_check keys that older BPM releases do not know' do
        bpm = YAML.safe_load(template.render({}, spec: instance_spec_with_supervisor('monit')))
        expect(process_named(bpm, 'bosh-dns')).not_to have_key('ready_check')
        expect(process_named(bpm, 'bosh-dns')).not_to have_key('ready_timeout')
      end
    end
  end

  describe 'bin/ready_check' do
    let(:template) { job.template('bin/ready_check') }

    it 'fails as soon as the first check fails, instead of reporting only the last one' do
      expect(job.template('bin/ready_check').render({}).lines.first).to match(/^#!\/bin\/bash -e\b/)
    end

    context 'when bosh-dns is not the system resolver' do
      let(:rendered) { template.render({'override_nameserver' => false, 'configure_systemd_resolved' => false}) }

      it 'makes one bounded check against the bosh-dns address and port' do
        expect(rendered.scan('bosh-dns-wait').length).to eq(1)
        expect(rendered).to include('--address 169.254.0.2 --port 53')
        expect(rendered).to include('--timeout 3s')
        expect(rendered).not_to include('5m')
      end
    end

    context 'on Noble and later (configure_systemd_resolved: true, override_nameserver: false)' do
      let(:rendered) { template.render({'override_nameserver' => false, 'configure_systemd_resolved' => true}) }

      it 'checks bosh-dns directly and also via the system resolver, as bin/wait does' do
        expect(rendered.scan('bosh-dns-wait').length).to eq(2)
        expect(rendered).to match(%r{bosh-dns-wait --checkDomain upcheck\.bosh-dns\. --timeout 3s})
      end
    end
  end

  describe 'bin/pre-start' do
    let(:template) { job.template('bin/pre-start') }

    context 'when use_bpm is false (default)' do
      it 'starts bosh-dns via the ctl script so DNS is available during other jobs pre-starts' do
        rendered = template.render({})
        expect(rendered).to include('/var/vcap/jobs/bosh-dns/bin/bosh_dns_ctl start')
        expect(rendered).not_to include('bpm start bosh-dns')
      end

      context 'when health.enabled is true' do
        it 'starts the health process via ctl before bosh-dns' do
          rendered = template.render({'health' => {'enabled' => true}})
          expect(rendered).to match(%r{bosh_dns_health_ctl start.*bosh_dns_ctl start}m)
          expect(rendered).not_to include('bpm start')
        end
      end

      context 'when health.enabled is false (default)' do
        it 'does not start the health process' do
          rendered = template.render({})
          expect(rendered).not_to include('bosh-dns-health')
          expect(rendered).not_to include('bosh_dns_health_ctl')
        end
      end
    end

    context 'when use_bpm is true' do
      it 'starts bosh-dns via bpm so DNS is available during other jobs pre-starts' do
        rendered = template.render({'use_bpm' => true})
        expect(rendered).to include('/var/vcap/jobs/bpm/bin/bpm start bosh-dns')
        expect(rendered).not_to include('bosh_dns_ctl start')
      end

      context 'when health.enabled is true' do
        it 'starts the health process via bpm before bosh-dns' do
          rendered = template.render({'use_bpm' => true, 'health' => {'enabled' => true}})
          expect(rendered).to match(%r{bpm start bosh-dns -p bosh-dns-health.*bpm start bosh-dns$}m)
        end
      end

      context 'when health.enabled is false (default)' do
        it 'does not start the health process' do
          rendered = template.render({'use_bpm' => true})
          expect(rendered).not_to include('bosh-dns-health')
        end
      end
    end

    context 'when supervised by bpm' do
      let(:spec) { instance_spec_with_supervisor('bpm') }
      let(:props) { {'override_nameserver' => false, 'configure_systemd_resolved' => true} }
      let(:rendered) { template.render(props, spec: spec) }

      it 'starts the supervised bosh-dns job and waits for it, instead of bpm start' do
        expect(rendered).to match(%r{^/var/vcap/bosh/bin/bosh-job-ctl start --force bosh-dns$})
        expect(rendered).not_to include('bpm start')
        expect(rendered).not_to include('bosh_dns_ctl start')
        expect(rendered).not_to include('bosh_dns_health_ctl')
      end

      it 'starts the job once, whether or not health is enabled and whatever use_bpm says' do
        [{}, {'health' => {'enabled' => true}}, {'use_bpm' => true, 'health' => {'enabled' => true}}].each do |extra|
          out = template.render(props.merge(extra), spec: spec)
          expect(out.scan('bosh-job-ctl start').length).to eq(1)
          expect(out).not_to include('bpm start')
        end
      end

      it 'still sets up the network interface and resolver integration before starting' do
        expect(rendered).to match(/^create_network_interface$/)
        expect(rendered).to match(/bosh-dns-systemd-resolved-updater.*bosh-job-ctl start/m)
      end

      it 'still creates the loopback alias when configure_systemd_resolved is false' do
        out = template.render({'override_nameserver' => false}, spec: spec)
        expect(out).to match(/^create_network_alias$/)
      end

      it 'does not start bosh-dns-resolvconf' do
        expect(rendered).not_to include('resolvconf_ctl')
      end

      it 'refuses override_nameserver: true with a message that says what to use instead' do
        expect do
          template.render({'override_nameserver' => true, 'configure_systemd_resolved' => true}, spec: spec)
        end.to raise_error(RuntimeError, /override_nameserver is not supported when bosh-dns is supervised by bpm; use configure_systemd_resolved/)
      end

      it 'refuses the default override_nameserver: true, and only says systemd in the property name' do
        expect { template.render({}, spec: spec) }.to raise_error(RuntimeError) { |e|
          expect(e.message.gsub('configure_systemd_resolved', '')).not_to match(/systemd/i)
        }
      end
    end

    context 'when supervised by monit' do
      let(:spec) { instance_spec_with_supervisor('monit') }

      it 'keeps starting the processes itself and allows override_nameserver: true' do
        rendered = template.render({'use_bpm' => true, 'health' => {'enabled' => true}, 'override_nameserver' => true}, spec: spec)
        expect(rendered).to match(%r{bpm start bosh-dns -p bosh-dns-health.*bpm start bosh-dns$}m)
        expect(rendered).to include('bosh_dns_resolvconf_ctl start')
        expect(rendered).not_to include('bosh-job-ctl')
      end
    end

    context 'when the Director does not provide spec.supervisor (older Director)' do
      it 'behaves as under monit' do
        rendered = template.render({'use_bpm' => true})
        expect(rendered).to include('/var/vcap/jobs/bpm/bin/bpm start bosh-dns')
        expect(rendered).not_to include('bosh-job-ctl')
      end
    end

    context 'on Jammy (configure_systemd_resolved: false)' do
      let(:rendered) { template.render({'override_nameserver' => true, 'configure_systemd_resolved' => false}) }

      it 'invokes the loopback alias setup and not the systemd-resolved path' do
        expect(rendered).to match(/^create_network_alias$/)
        expect(rendered).not_to include('bosh-dns-systemd-resolved-updater')
      end
    end

    context 'on Noble (configure_systemd_resolved: true)' do
      let(:rendered) { template.render({'override_nameserver' => false, 'configure_systemd_resolved' => true}) }

      it 'invokes the dummy interface setup and runs the systemd-resolved updater' do
        expect(rendered).to match(/^create_network_interface$/)
        expect(rendered).to include('bosh-dns-systemd-resolved-updater')
        expect(rendered).to include('resolvectl default-route bosh-dns no')
      end
    end
  end

  describe 'monit' do
    context 'when use_bpm is false (default)' do
      let(:rendered) { render_monit({}) }

      it 'uses the ctl script pidfile and start/stop programs' do
        expect(rendered).to include('with pidfile /var/vcap/sys/run/bosh-dns/bosh-dns.pid')
        expect(rendered).to include('start program "/var/vcap/jobs/bosh-dns/bin/bosh_dns_ctl start"')
        expect(rendered).to include('stop program "/var/vcap/jobs/bosh-dns/bin/bosh_dns_ctl stop"')
        expect(rendered).not_to include('/var/vcap/jobs/bpm/bin/bpm')
      end

      context 'when health.enabled is true' do
        let(:rendered) { render_monit({'health' => {'enabled' => true}}) }

        it 'uses the health ctl script pidfile and start/stop programs' do
          expect(rendered).to include('with pidfile /var/vcap/sys/run/bosh-dns/bosh_dns_health.pid')
          expect(rendered).to include('start program "/var/vcap/jobs/bosh-dns/bin/bosh_dns_health_ctl start"')
          expect(rendered).to include('stop program "/var/vcap/jobs/bosh-dns/bin/bosh_dns_health_ctl stop"')
        end
      end
    end

    context 'when use_bpm is true' do
      let(:rendered) { render_monit({'use_bpm' => true}) }

      it 'uses the bpm pidfile and start/stop programs' do
        expect(rendered).to include('with pidfile /var/vcap/sys/run/bpm/bosh-dns/bosh-dns.pid')
        expect(rendered).to include('start program "/var/vcap/jobs/bpm/bin/bpm start bosh-dns"')
        expect(rendered).to include('stop program "/var/vcap/jobs/bpm/bin/bpm stop bosh-dns"')
        expect(rendered).not_to include('bosh_dns_ctl')
      end

      context 'when health.enabled is true' do
        let(:rendered) { render_monit({'use_bpm' => true, 'health' => {'enabled' => true}}) }

        it 'uses the bpm health pidfile and start/stop programs' do
          expect(rendered).to include('with pidfile /var/vcap/sys/run/bpm/bosh-dns/bosh-dns-health.pid')
          expect(rendered).to include('start program "/var/vcap/jobs/bpm/bin/bpm start bosh-dns -p bosh-dns-health"')
          expect(rendered).to include('stop program "/var/vcap/jobs/bpm/bin/bpm stop bosh-dns -p bosh-dns-health"')
        end
      end
    end
  end

end
