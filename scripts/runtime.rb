# frozen_string_literal: true

class Router
  TEST_API = 19_909
  TEST_HTTP = 19_789

  def api(port, auth, endpoint)
    text = run('curl', '-q', '-fsS', '--noproxy', '*', '--max-time', '4', '-H', "@#{auth}",
               "http://127.0.0.1:#{port}/#{endpoint}")
    # The OpenWrt ruby-yaml package is available even when ruby-json isn't.
    YAML.safe_load(text, aliases: false)
  end

  def controller(key, port)
    raise Stop, 'Invalid controller settings' unless (1..65_535).cover?(port) && !key.empty? && !key.match?(/[[:cntrl:]]/)

    auth = "controller-#{Process.pid}.key"
    write(auth, "Authorization: Bearer #{key}\n")
    begin
      yield port, auth
    ensure
      File.unlink(auth)
    end
  end

  def live_controller(&block)
    controller(get('config.dashboard_password'), Integer(get('config.cn_port'), 10), &block)
  end

  def wait_ready(port, auth, expected: nil, pid: nil, restore: false)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 65
    loop do
      sleep 1
      raise Stop, 'Isolated Mihomo exited' if pid && Process.waitpid(pid, Process::WNOHANG)
      begin
        if !pid
          path = restore ? @plan.fetch('previous') : config
          marker = '/tmp/openclash.change'
          raise Stop, 'Profile not active yet' unless get('config.config_path') == path && File.file?(marker) &&
            File.read(marker).include?("#{path} #edited time#") && get('config.enable') == '1'
        end
        api(port, auth, 'version').fetch('version')
        return if restore

        groups = api(port, auth, 'proxies').fetch('proxies')
        sources = api(port, auth, 'providers/proxies').fetch('providers')
        rules = api(port, auth, 'providers/rules').fetch('providers')
        return Aggregate.verify(@plan, groups, sources, rules, expected)
      rescue Stop, Aggregate::Error, KeyError
        raise if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      end
    end
  end

  def connectivity(proxy: false)
    args = proxy ? ['--noproxy', '', '--proxy', "http://127.0.0.1:#{TEST_HTTP}"] : ['--noproxy', '*']
    code = run('curl', '-q', '-sS', '--max-time', '15', *args, '-o', File::NULL, '-w', '%{http_code}', Aggregate::PROBE)
    raise Stop, 'HTTP connectivity probe failed' unless code == '204'
  end

  def check
    unchanged!('before.uci')
    check_files!
    raise Stop, 'A test directory already exists. Start a fresh run.' if File.exist?('test')
    raise Stop, 'Test ports are busy' if run('netstat', '-lnt').match?(/:(?:#{TEST_API}|#{TEST_HTTP})\s/)

    Dir.mkdir('test', 0o700)
    %w[proxy_provider rule_provider].each { |d| Dir.mkdir("test/#{d}", 0o700) }
    %w[GeoSite.dat GeoIP.dat Country.mmdb].each do |file|
      IO.copy_stream("#{ROOT}/#{file}", "test/#{file}") if File.file?("#{ROOT}/#{file}")
    end
    key = File.read('/proc/sys/kernel/random/uuid').strip
    data = YAML.safe_load(File.read('merged.yaml'), aliases: true)
    data.fetch('rule-providers').each_value { |rp| rp['path'] = "./rule_provider/#{File.basename(rp.fetch('path'))}" }
    data.merge!('port' => 0, 'socks-port' => 0, 'mixed-port' => TEST_HTTP, 'allow-lan' => false,
                'external-controller' => "127.0.0.1:#{TEST_API}", 'secret' => key, 'ipv6' => false)
    write('test/config.yaml', YAML.dump(data))
    home = File.expand_path('test')
    pid = Process.spawn(CORE, '-d', home, '-f', "#{home}/config.yaml", gid: 65_534,
                        in: File::NULL, out: 'test/core.log', err: [:child, :out])
    begin
      counts = controller(key, TEST_API) { |port, auth| wait_ready(port, auth, pid: pid) }
      connectivity(proxy: true)
      check_files!
      write('checked.yaml', YAML.dump(counts))
    ensure
      stop_test(pid)
    end
    puts 'Isolated check passed. No profile switched.'
  end

  def stop_test(pid)
    return if Process.waitpid(pid, Process::WNOHANG)

    Process.kill('TERM', pid)
    30.times do
      return if Process.waitpid(pid, Process::WNOHANG)

      sleep 0.1
    end
    Process.kill('KILL', pid)
    Process.waitpid(pid)
  rescue Errno::ECHILD, Errno::ESRCH
    nil
  end

  def unchanged!(snapshot)
    clean!
    raise Stop, 'OpenClash changed. Stop and inspect again.' unless previous == @plan.fetch('previous') && File.binread(UCI) == File.binread(snapshot)
  end

  # -t isolates pending changes. -P would silently disable the commit.
  def delta(*args)
    run('uci', '-q', '-t', @delta, *args)
  end

  def transaction
    @delta = File.expand_path("delta-#{Process.pid}-#{rand(1_000_000)}")
    Dir.mkdir(@delta, 0o700)
    original = File.binread(UCI)
    yield
    clean!
    raise Stop, 'Concurrent UCI edit detected' unless File.binread(UCI) == original

    delta('commit', 'openclash')
  end

  def add_section(type, settings)
    section = delta('add', 'openclash', type)
    raise Stop, 'Failed to create UCI section' unless section.match?(/\A\w+\z/)

    settings.each { |k, v| delta('set', "openclash.#{section}.#{k}=#{v}") }
    "openclash.#{section}"
  end

  def confirmed!(type, name, expected)
    matches = sections(type).select { |s| get("#{s}.name") == name }
    raise Stop, 'Cannot confirm committed UCI settings' unless matches.one? && expected.all? do |key, value|
      get("#{matches.first}.#{key}") == value
    end
  end

  def install(auto_template: false)
    raise Stop, 'Isolated check required' unless File.file?('checked.yaml')
    unchanged!('before.uci')
    check_files!
    names = @plan.fetch('sources')
    vacant!(names)
    raise Stop, 'Template changed' unless template == @plan.fetch('template')

    address = Aggregate.addresses(names.size).join("\n")
    sub = { 'name' => @target, 'address' => address, 'sub_convert' => '1', 'convert_address' => Aggregate::CONVERTER,
            'template' => template, 'keyword_option' => '0', 'enabled' => auto_template ? '1' : '0' }
    %w[emoji udp skip_cert_verify sort node_type rule_provider tfo tls13].each { |option| sub[option] = 'false' }
    overwrite = { 'name' => "#{@target}-local", 'type' => 'file', 'enable' => '1', 'order' => '1',
                  'update_days' => 'off', 'update_hour' => 'off' }
    created = []
    begin
      transaction do
        id = add_section('config_subscribe', sub)
        raise Stop, 'UCI placeholder mismatch' unless delta('get', "#{id}.address") == address
        scope = add_section('config_overwrite', overwrite)
        delta('add_list', "#{scope}.config=#{config}")
        raise Stop, 'UCI scope mismatch' unless delta('get', "#{scope}.config") == config

        { mod => 'module-local', config => 'profile.yaml' }.each do |dest, source|
          File.open(dest, 'wbx', 0o600) do |f|
            created << dest
            f.write(File.binread(source))
          end
        end
      end
    rescue StandardError
      created.each { |file| File.unlink(file) } if File.binread(UCI) == File.binread('before.uci')
      raise
    end
    confirmed!('config_subscribe', @target, sub)
    confirmed!('config_overwrite', overwrite['name'], overwrite.merge('config' => config))
    raise Stop, 'Unexpected active profile after install' unless previous == @plan['previous']

    write('installed.uci', File.binread(UCI))
    puts "Installed inactive profile #{@target}. Native template updates=#{auto_template}."
  end

  def switch(path)
    transaction do
      delta('set', "openclash.config.config_path=#{path}")
      delta('set', 'openclash.config.enable=1') if path == @plan['previous']
    end
    raise Stop, 'Profile switch not committed' unless get('config.config_path') == path

    raise Stop, 'Restart failed' unless system('/etc/init.d/openclash', 'restart', out: ['restart.log', 'a'], err: [:child, :out], umask: 0o022)
  end

  def verify
    counts = read_yaml('checked.yaml')
    live_controller { |port, auth| wait_ready(port, auth, expected: counts) }
    run('nslookup', 'www.gstatic.com', '127.0.0.1')
    connectivity
    puts 'Active profile, providers, groups, DNS and HTTPS verified.'
  end

  def rollback
    prior = @plan.fetch('previous')
    raise Stop, 'Rollback refused: profile changed or previous file missing' unless previous == config && File.file?(prior)

    clean!
    switch(prior)
    live_controller { |port, auth| wait_ready(port, auth, restore: true) }
    puts 'Previous profile restored. Aggregate retained, not active.'
  end

  def activate
    unchanged!('installed.uci')
    check_files!
    raise Stop, 'Installed files changed' unless File.binread(mod) == File.binread('module-local') && File.binread(config) == File.binread('profile.yaml')
    live_controller { |port, auth| api(port, auth, 'version').fetch('version') }
    success = false
    begin
      switch(config)
      verify
      runtime = "#{ROOT}/#{@target}.yaml"
      File.chmod(0o600, runtime) if File.file?(runtime) && !File.symlink?(runtime)
      success = true
    ensure
      unless success
        warn 'Activation failed. Checking whether the previous profile can be restored.'
        rollback if get('config.config_path') == config
      end
    end
  end
end
