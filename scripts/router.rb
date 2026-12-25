# encoding: UTF-8
# frozen_string_literal: true

# `inspect` also works over stdin. All other commands run from a fresh, private directory.
require 'yaml'

class Router
  ROOT = '/etc/openclash'
  UCI = '/etc/config/openclash'
  LIB = '/usr/share/openclash'
  CORE = "#{ROOT}/core/clash_meta"
  LABEL = /\A[\p{L}\p{N}][\p{L}\p{N}_.-]{0,47}\z/
  TARGET = /\A[A-Za-z0-9][A-Za-z0-9_-]{0,31}\z/
  SOURCE = %r{\Ahttps://[A-Za-z0-9.-]+(?::[0-9]{1,5})?/[A-Za-z0-9._~:/?&=%@,+;!-]+\z}
  class Stop < StandardError; end

  def run(*args, optional: false)
    result = IO.popen(args, err: File::NULL, &:read)
    raise Stop, "#{File.basename(args[0])} failed" unless $?.success? || optional

    result.chomp
  end

  def get(field)
    run('uci', '-q', 'get', "openclash.#{field}", optional: true)
  end

  def sections(type)
    result = []
    loop do
      section = "@#{type}[#{result.size}]"
      break unless get(section) == type

      result << section
    end
    result
  end

  def sources
    sections('config_subscribe').map do |section|
      name = get("#{section}.name")
      url = get("#{section}.address")
      ua = get("#{section}.sub_ua")
      status = if !LABEL.match?(name) then 'unsupported-name'
               elsif %w[0 off false no].include?(get("#{section}.enabled")) then 'disabled'
               elsif !SOURCE.match?(url) then 'not-single-https'
               elsif !get("#{section}.sub_headers").empty? || ua.match?(/[[:cntrl:]$]/) then 'custom-headers'
               else 'candidate'
               end
      { 'name' => name, 'url' => url, 'ua' => ua, 'status' => status }
    end
  end

  def clean!
    %w[openclash dhcp].each do |pkg|
      raise Stop, "Uncommitted UCI changes: #{pkg}" unless run('uci', 'changes', pkg).empty?
    end
  end

  def previous
    path = get('config.config_path')
    raise Stop, 'Expected an existing active YAML profile' unless File.dirname(path) == "#{ROOT}/config" &&
      LABEL.match?(File.basename(path, '.yaml')) && path.end_with?('.yaml') && File.file?(path)

    path
  end

  def inventory
    raise Stop, 'OpenClash UCI not found' unless File.file?(UCI)

    path = get('config.config_path')
    label = File.basename(path, '.yaml')
    puts "active=#{LABEL.match?(label) ? label : '[unset/other]'} enabled=#{get('config.enable') == '1'}"
    puts "core=#{File.executable?(CORE)} yaml_module=#{File.file?("#{LIB}/YAML.rb")} overrides=#{sections('config_overwrite').size}"
    sources.each_with_index do |s, i|
      puts "#{i}: #{LABEL.match?(s['name']) ? s['name'] : '[redacted]'} #{s['status']}"
    end
    clean!
  end

  def select_sources(names)
    raise Stop, 'Select at least two distinct sources' unless names.size >= 2 && names.uniq == names
    available = sources.group_by { |s| s['name'] }
    selected = names.map do |name|
      matches = available.fetch(name, [])
      raise Stop, 'Missing, ambiguous or unsupported source' unless matches.one? && matches.first['status'] == 'candidate'

      matches.first
    end
    raise Stop, 'Duplicate subscription URL' unless selected.map { |s| s['url'] }.uniq.size == names.size

    selected
  end

  def config
    "#{ROOT}/config/#{@target}.yaml"
  end

  def mod
    "#{ROOT}/overwrite/#{@target}-local"
  end

  def vacant!(names)
    paths = [config, mod, "#{ROOT}/#{@target}.yaml", "#{ROOT}/history/#{@target}.db", "#{ROOT}/backup/#{@target}.yaml"]
    names.each { |n| paths << "#{ROOT}/proxy_provider/#{@target}-#{n}.yaml" }
    raise Stop, 'Target or cache already exists' if paths.any? { |f| File.exist?(f) || File.symlink?(f) }
    { 'config_subscribe' => @target, 'config_overwrite' => "#{@target}-local" }.each do |type, name|
      raise Stop, 'Target UCI entry already exists' if sections(type).any? { |s| get("#{s}.name") == name }
    end
  end

  def template
    rows = File.readlines("#{LIB}/res/sub_ini.list", chomp: true).map { |s| s.split(',') }
    matches = rows.select { |row| row[1] == 'Custom_Clash.ini' && row[2] == Aggregate::TEMPLATE }
    raise Stop, 'Standard Custom_Clash.ini unavailable' unless matches.one? && !matches.first[0].empty?

    matches.first[0]
  end

  def write(path, text)
    File.open(path, 'wbx', 0o600) { |f| f.write(text) }
  end

  def read_yaml(path)
    YAML.safe_load(File.read(path), aliases: false)
  end

  def fingerprints
    result = run('sha256sum', 'plan.yaml', 'profile.yaml', 'module-local', 'merged.yaml')
    raise Stop, 'Cannot fingerprint staged files' unless result.lines.size == 4

    result
  end

  def check_files!
    raise Stop, 'Staged files changed. Prepare again.' unless fingerprints == File.read('prepared.sha256')
  end

  def prepare(target, *names)
    raise Stop, 'Invalid target name' unless TARGET.match?(target)
    raise Stop, 'OpenClash must already be enabled' unless get('config.enable') == '1'
    raise Stop, 'Missing Mihomo core' unless File.executable?(CORE)
    raise Stop, 'Use a fresh staging directory' if File.exist?('before.uci')

    @target = target
    clean!
    write('before.uci', File.binread(UCI))
    selected = select_sources(names)
    vacant!(names)
    active = previous
    title = template
    require "#{LIB}/YAML.rb"
    raise Stop, 'Unsupported OpenClash YAML module' unless YAML.respond_to?(:overwrite_run) && YAML.respond_to?(:original_dump)

    raw = YAML.safe_load(run(*Aggregate.request(names.size)), aliases: false)
    patch, plan = Aggregate.build(raw, target, selected)
    plan.merge!('previous' => active, 'template' => title)
    # Keep only the reviewed structure and reconstruct the placeholder providers locally.
    raw['proxy-providers'] = Aggregate.placeholders(names.size).to_h do |id, url|
      [id, { 'type' => 'http', 'url' => url, 'path' => "./providers/#{id}.yaml", 'interval' => 3600 }]
    end
    raw.merge!('port' => 7890, 'socks-port' => 7891, 'allow-lan' => false,
               'external-controller' => '127.0.0.1:9090', 'log-level' => 'info')
    profile = YAML.original_dump(raw, line_width: -1)
    block = YAML.original_dump(patch, line_width: -1).sub(/\A---\n/, '')
    raise Stop, 'Unsafe module variable expansion' if block.include?('$')

    write('profile.yaml', profile)
    write('module-local', "[YAML]\n#{block}")
    write('patch.yaml', block)
    write('manifest', "M #{target}-local\nY #{File.expand_path('patch.yaml')}\n")
    write('merged.yaml', profile)
    # OpenClash can log parse errors with input fragments. Keep its output off the console.
    saved = $stdout
    begin
      File.open('merge.log', 'w') do |log|
        $stdout = log
        YAML.overwrite_run('merged.yaml', 'manifest')
      end
    ensure
      $stdout = saved
    end
    merged = YAML.safe_load(File.read('merged.yaml'), aliases: true)
    Aggregate.check_merge(merged, raw, patch, plan)
    raise Stop, 'Unresolved placeholder' if File.read('merged.yaml').include?('.invalid/nodes')

    write('plan.yaml', YAML.original_dump(plan))
    write('prepared.sha256', fingerprints)
    puts "Prepared #{target}: sources=#{names.size} groups=#{merged['proxy-groups'].size} rules=#{merged['rules'].size}. Active profile unchanged."
  end

  def execute(command, *args)
    return inventory if command == 'inspect' && args.empty?

    stat = File.stat('.')
    raise Stop, 'Use a private /tmp/oc-aggregate.XXXXXX directory' unless Dir.pwd.match?(%r{\A/tmp/oc-aggregate\.[a-zA-Z0-9]+\z}) &&
      stat.uid.zero? && (stat.mode & 0o077).zero?

    require_relative 'aggregate'
    require_relative 'runtime'
    return prepare(*args) if command == 'prepare'

    auto_template = command == 'install' && args == ['--auto-template']
    args.clear if auto_template
    raise Stop, 'Expected check, install, activate, verify or rollback' unless %w[check install activate verify rollback].include?(command) && args.empty?

    @plan = read_yaml('plan.yaml')
    @target = @plan.fetch('target')
    raise Stop, 'Invalid plan' unless TARGET.match?(@target) && @plan.fetch('sources').all? { |n| LABEL.match?(n) }

    return install(auto_template: auto_template) if command == 'install'

    public_send(command)
  end
end

if $PROGRAM_NAME == __FILE__
  File.umask(0o077)
  begin
    Router.new.execute(*ARGV)
  rescue Router::Stop => e
    abort e.message
  rescue LoadError, StandardError => e
    # Never print a parser exception or backtrace containing subscription data.
    abort e.message if defined?(Aggregate::Error) && e.is_a?(Aggregate::Error)
    abort "Stopped (#{e.class}). Check dependencies, command arguments and input format on the router."
  end
end
