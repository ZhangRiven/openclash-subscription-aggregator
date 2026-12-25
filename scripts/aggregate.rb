# frozen_string_literal: true

require 'yaml'

module Aggregate
  class Error < StandardError; end

  CONVERTER = 'https://api.asailor.org/sub'
  TEMPLATE = 'https://raw.githubusercontent.com/Aethersailor/Custom_OpenClash_Rules/refs/heads/main/cfg/Custom_Clash.ini'
  PROBE = 'https://www.gstatic.com/generate_204'
  NOTICES = '剩余流量|距离下次重置|套餐到期|建议一天更新一次订阅|★\s*(官\s*网|发\s*布|Tips:)'
  NOTICES_PATTERN = Regexp.new(NOTICES)
  RULE_URL = %r{\Ahttps://cdn\.jsdelivr\.net/gh/Aethersailor/Custom_OpenClash_Rules@main/rule/[\w-]+\.(?:mrs|yaml|list)\z}
  RULE_PATH = %r{\A\./(?:providers|rule_provider)/[\w-]+\.(?:mrs|yaml|list)\z}
  TOP = %w[port socks-port allow-lan mode log-level external-controller proxy-providers proxy-groups rules rule-providers].freeze
  GROUP = %w[name type use filter proxies url interval tolerance empty-fallback].freeze

  module_function

  # No source, label, router identifier or HTTP header is an input to this request.
  def placeholders(count)
    raise Error, 'Choose at least two sources' unless count >= 2

    (1..count).to_h { |n| ["Sub#{n}", "https://sub#{n}.invalid/nodes"] }
  end

  def addresses(count)
    placeholders(count).map { |id, url| "provider:#{id},#{url}" }
  end

  def request(count)
    ['curl', '-q', '-fsS', '--proto', '=https', '--max-time', '40', '--max-filesize', '1048576',
     '-G', CONVERTER, '--data-urlencode', "url=#{addresses(count).join('|')}", '--data-urlencode', "config=#{TEMPLATE}",
     '-d', 'target=clash&new_name=true&include=&exclude=&emoji=false&list=false&sort=false&scv=false&append_type=false&fdn=true']
  end

  def validate(raw, count)
    dummy = placeholders(count)
    raise Error, 'Unexpected template options' unless raw.is_a?(Hash) && (raw.keys - TOP).empty? && raw['mode'] == 'rule'
    providers = raw.fetch('proxy-providers')
    raise Error, 'Converter did not preserve provider placeholders' unless providers.keys.sort == dummy.keys.sort && dummy.all? do |id, url|
      providers[id]['type'] == 'http' && providers[id]['url'] == url
    end
    sets = raw.fetch('rule-providers')
    raise Error, 'Unrecognized rule resource' unless sets.is_a?(Hash) && !sets.empty? && sets.all? do |name, rp|
      name.match?(/\A[\w-]+\z/) && (rp.keys - %w[type behavior url path format interval]).empty? &&
        rp['type'] == 'http' && RULE_URL.match?(rp['url']) && RULE_PATH.match?(rp['path'])
    end
    groups = raw.fetch('proxy-groups')
    raise Error, 'Unexpected group settings' unless groups.is_a?(Array) && groups.all? do |g|
      (g.keys - GROUP).empty? && %w[select url-test].include?(g['type']) &&
        (!g.key?('url') || g['url'] == PROBE) && (!g.key?('use') || g['use'] == dummy.keys)
    end
    rules = raw.fetch('rules')
    raise Error, 'Missing or invalid rules' unless rules.is_a?(Array) && rules.all? { |s| s.is_a?(String) } && rules.last.to_s.start_with?('MATCH,')

    %w[手动选择 自动选择].zip(%w[select url-test]).map do |label, type|
      matches = groups.select do |g|
        g['name'].include?(label) && g['type'] == type && g['use'] == dummy.keys && [nil, '.*'].include?(g['filter'])
      end
      raise Error, 'Expected exactly one full manual and automatic group' unless matches.one?

      matches.first['name']
    end
  end

  def provider(target, source)
    name = source.fetch('name')
    data = {
      'type' => 'http', 'url' => source.fetch('url'), 'interval' => 7200, 'proxy' => 'DIRECT',
      'path' => "./proxy_provider/#{target}-#{name}.yaml",
      'health-check' => { 'enable' => true, 'url' => PROBE, 'interval' => 300, 'lazy' => true },
      'override' => { 'additional-prefix' => "[#{name}] " }
    }
    data['header'] = { 'User-Agent' => [source['ua']] } unless source['ua'].to_s.empty?
    data
  end

  def build(raw, target, sources)
    main, auto = validate(raw, sources.length)
    ids = placeholders(sources.length).keys
    providers = ids.zip(sources).to_h { |id, source| [id, provider(target, source)] }
    extras = [
      { 'name' => '全部节点', 'type' => 'select', 'use' => ids.dup },
      { 'name' => '故障转移', 'type' => 'fallback', 'use' => ids.dup, 'url' => PROBE,
        'interval' => 300, 'lazy' => true, 'exclude-filter' => NOTICES }
    ]
    ids.zip(sources).each { |id, s| extras << { 'name' => "#{s['name']} 节点", 'type' => 'select', 'use' => [id] } }
    labels = extras.map { |g| g['name'] }
    names = raw['proxy-groups'].map { |g| g['name'] } + labels
    raise Error, 'Group name collision' unless names.uniq == names

    patch = {
      'proxy-providers!' => providers,
      'rule-providers*' => { 'where' => { 'type' => 'http' }, 'set' => { 'proxy' => 'DIRECT' } },
      'proxy-groups*' => { 'where' => { 'name' => main }, 'set' => { 'proxies+' => labels } },
      '<proxy-groups>*' => { 'where' => { 'type' => 'url-test' }, 'set' => { 'exclude-filter' => NOTICES } },
      'proxy-groups+' => extras
    }
    plan = { 'target' => target, 'sources' => sources.map { |s| s['name'] }, 'main' => main, 'auto' => auto,
             'rules' => raw['rule-providers'].keys, 'labels' => labels }
    [patch, plan]
  end

  def check_merge(merged, raw, patch, plan)
    groups = merged.fetch('proxy-groups')
    main = groups.find { |g| g['name'] == plan['main'] }
    ok = merged['proxy-providers'] == patch['proxy-providers!'] && merged['rules'] == raw['rules'] &&
         merged['rule-providers'].values.all? { |rp| rp['proxy'] == 'DIRECT' } &&
         (plan['labels'] - main.fetch('proxies')).empty? && (patch['proxy-groups+'] - groups).empty? &&
         groups.select { |g| g['type'] == 'url-test' }.all? { |g| g['exclude-filter'] == NOTICES }
    raise Error, 'OpenClash did not apply the scoped module as expected' unless ok
  end

  # Compare membership, not just sizes. A duplicate can otherwise mask a missing node.
  def verify(plan, groups, providers, rules, expected = nil)
    all = []
    counts = {}
    placeholders(plan['sources'].length).keys.zip(plan['sources']).each do |id, name|
      src = providers.fetch(id)
      nodes = src.fetch('proxies').map { |node| node.fetch('name') }
      raise Error, "Invalid or empty source #{id}" unless src['vehicleType'] == 'HTTP' && !nodes.empty? &&
                                                        nodes.all? { |node| node.start_with?("[#{name}] ") }
      raise Error, "Source group mismatch: #{id}" unless groups.fetch("#{name} 节点").fetch('all').sort == nodes.sort

      all.concat(nodes)
      counts[id] = nodes.size
    end
    raise Error, 'Source counts changed since isolated check' if expected && counts != expected
    raise Error, 'Duplicate node name' unless all.uniq.size == all.size

    routes = all.reject { |node| NOTICES_PATTERN.match?(node) }
    raise Error, 'No routing candidates' if routes.empty?
    { '全部节点' => all, '故障转移' => routes, plan['auto'] => routes }.each do |label, members|
      raise Error, 'Aggregate group membership mismatch' unless groups.fetch(label).fetch('all').sort == members.sort
    end
    raise Error, 'Missing group reference' unless (plan['labels'] - groups.fetch(plan['main']).fetch('all')).empty?
    raise Error, 'Rule sets not ready' unless plan['rules'].all? { |name| rules.fetch(name).fetch('ruleCount').positive? }

    puts "#{counts.map { |id, n| "#{id}=#{n}" }.join(' ')} total=#{all.size} candidates=#{routes.size} rulesets=#{plan['rules'].size}"
    counts
  end

end
