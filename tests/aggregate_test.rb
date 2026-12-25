# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require './scripts/aggregate'
require './scripts/router'
require './scripts/runtime'

class AggregateTest < Minitest::Test
  def setup
    @sources = %w[Alpha Bravo 来源三].map do |name|
      { 'name' => name, 'url' => "https://example.invalid/private/#{name}", 'ua' => 'demo-client' }
    end
    @raw = template(3)
    @patch, @plan = Aggregate.build(@raw, 'Demo', @sources)
  end

  def template(n)
    dummy = Aggregate.placeholders(n)
    { 'mode' => 'rule', 'rules' => ['MATCH,手动选择'],
      'proxy-providers' => dummy.transform_values { |url| { 'type' => 'http', 'url' => url } },
      'proxy-groups' => [
        { 'name' => '手动选择', 'type' => 'select', 'use' => dummy.keys, 'proxies' => ['自动选择'] },
        { 'name' => '自动选择', 'type' => 'url-test', 'use' => dummy.keys, 'url' => Aggregate::PROBE }
      ],
      'rule-providers' => { 'Demo' => { 'type' => 'http', 'path' => './providers/Demo.mrs',
        'url' => 'https://cdn.jsdelivr.net/gh/Aethersailor/Custom_OpenClash_Rules@main/rule/Demo.mrs' } } }
  end

  def test_private_urls_and_user_agents_stay_local
    request = Aggregate.request(3).join(' ')
    assert_includes request, Aggregate.addresses(3).join('|')
    @sources.each_with_index do |s, i|
      refute_includes request, s['name']
      refute_includes request, s['url']
      refute_includes request, s['ua']
      refute_includes YAML.dump(@plan), s['url']
      local = @patch['proxy-providers!'].fetch("Sub#{i + 1}")
      assert_equal s['url'], local['url']
      assert_equal [s['ua']], local.dig('header', 'User-Agent')
      assert_equal "[#{s['name']}] ", local.dig('override', 'additional-prefix')
    end
  end

  def test_two_sources_and_notice_scope
    patch, = Aggregate.build(template(2), 'Demo', @sources.first(2))
    all, fallback, *local = patch.fetch('proxy-groups+')
    assert_equal %w[Sub1 Sub2], all.fetch('use')
    assert_equal 2, local.size
    [all, *local].each { |g| refute g.key?('exclude-filter') }
    assert_match Regexp.new(fallback.fetch('exclude-filter')), '剩余流量 1G'
  end

  def test_reject_unexpected_template_and_rule_paths
    [->(d) { d['proxy-providers']['Sub1']['url'] = 'https://example.invalid/changed' },
     ->(d) { d['tun'] = { 'enable' => true } },
     ->(d) { d['rule-providers']['Demo']['path'] = '../Demo.mrs' },
     ->(d) { d['proxy-groups'][0]['filter'] = 'region' },
     ->(d) { d['proxy-groups'][1]['url'] = 'https://example.invalid/other' }].each do |change|
      data = template(3)
      change.call(data)
      assert_raises(Aggregate::Error) { Aggregate.build(data, 'Demo', @sources) }
    end
  end

  def test_duplicate_subscription_rejected
    router = Router.new
    sources = %w[A B].map { |n| { 'name' => n, 'url' => 'https://example.invalid/duplicate', 'status' => 'candidate' } }
    router.stub(:sources, sources) do
      assert_raises(Router::Stop) { router.select_sources(%w[A B]) }
      assert_raises(Router::Stop) { router.select_sources(%w[A A]) }
      assert_raises(Router::Stop) { router.select_sources(%w[A C]) }
    end
  end

  def test_snapshots_preserve_original_bytes_and_never_overwrite
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'before.uci')
      bytes = "line1\r\nline2\n".b
      Router.new.write(path, bytes)
      assert_equal bytes, File.binread(path)
      assert_raises(Errno::EEXIST) { Router.new.write(path, 'replacement') }
    end
  end

  def test_staged_changes_stop_install_before_any_uci_write
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        router = Router.new
        router.write('checked.yaml', 'checked')
        router.write('prepared.sha256', 'before')
        router.stub(:unchanged!, nil) do
          router.stub(:fingerprints, 'after') do
            error = assert_raises(Router::Stop) { router.install }
            assert_includes error.message, 'Staged files changed'
          end
        end
      end
    end
  end

  def test_live_groups_are_exact_sets
    sets = { 'Demo' => { 'ruleCount' => 1 } }
    groups = { '手动选择' => { 'all' => @plan['labels'] } }
    all = []
    providers = @sources.each_with_index.to_h do |s, i|
      names = ["[#{s['name']}] same", "[#{s['name']}] 剩余流量"]
      groups["#{s['name']} 节点"] = { 'all' => names }
      all.concat(names)
      ["Sub#{i + 1}", { 'vehicleType' => 'HTTP', 'proxies' => names.map { |n| { 'name' => n } } }]
    end
    groups['全部节点'] = { 'all' => all.reverse }
    %w[故障转移 自动选择].each { |label| groups[label] = { 'all' => all.grep(/same/) } }
    out, = capture_io { Aggregate.verify(@plan, groups, providers, sets) }
    assert_includes out, 'total=6 candidates=3'
    assert_raises(Aggregate::Error) { Aggregate.verify(@plan, groups, providers, sets, { 'Sub1' => 1 }) }
    groups['全部节点']['all'][0] = groups['全部节点']['all'][1]
    assert_raises(Aggregate::Error) { Aggregate.verify(@plan, groups, providers, sets) }
  end

  def test_failed_activation_requests_restore_only_for_our_profile
    mock = Class.new(Router) do
      attr_reader :restored
      def unchanged!(_snapshot); end
      def check_files!; end
      def mod = 'module-local'
      def config = 'profile.yaml'
      def live_controller; end
      def switch(path) = @active = path
      def get(_field) = @active
      def verify = raise(Router::Stop, 'mock failure')
      def rollback = @restored = true
    end
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        router = mock.new
        router.write('module-local', 'fake')
        router.write('profile.yaml', 'fake')
        capture_io { assert_raises(Router::Stop) { router.activate } }
        assert router.restored
        other = mock.new
        other.stub(:get, 'elsewhere') do
          capture_io { assert_raises(Router::Stop) { other.activate } }
          refute other.restored
        end
      end
    end
  end
end
