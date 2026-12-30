# frozen_string_literal: true

require_relative 'helper'
require_relative '../client'
require_relative '../saved_feeds'

class TestSavedFeeds < Test::Unit::TestCase
  include Plugin::Bluesky

  FEED = 'at://did:plc:a/app.bsky.feed.generator/'
  LIST = 'at://did:plc:a/app.bsky.graph.list/'

  # NSIDごとに、パラメータを受け取って応答するブロックを持つ
  FakeSession = Struct.new(:handlers) do
    def did = 'did:plc:me'
    def get(nsid, **params) = handlers.fetch(nsid).call(params)
  end

  def v2(*items) = [{ :$type => 'app.bsky.actor.defs#savedFeedsPrefV2', items: items.map { |type, value| { type:, value:, pinned: false, id: '1' } } }]

  def view(uri, name, purpose: SavedFeeds::CURATE_LIST) = { uri:, name:, displayName: name, purpose:, creator: { handle: "#{uri[-1]}.test" } }

  def session(prefs, **handlers)
    FakeSession.new({
      'app.bsky.actor.getPreferences' => ->(_) { { preferences: prefs } },
      'app.bsky.graph.getLists' => handlers.fetch(:lists, ->(_) { { lists: [] } }),
      'app.bsky.graph.getList' => handlers[:list],
      'app.bsky.feed.getFeedGenerators' => handlers[:feeds]
    }.compact)
  end

  def fetch(...) = SavedFeeds.fetch(session(...)).map(&:to_h)

  test '保存しているフィードとリストを見分ける' do
    prefs = [{ :$type => 'app.bsky.actor.defs#adultContentPref' }, *v2(%w[timeline following], ['feed', "#{FEED}x"], ['list', "#{LIST}y"])]
    assert_equal [["#{FEED}x"], ["#{LIST}y"]], SavedFeeds.saved_uris(prefs)
  end

  test '古い形式の設定も読む' do
    old = { :$type => 'app.bsky.actor.defs#savedFeedsPref', pinned: ["#{FEED}x"], saved: ["#{FEED}x", "#{LIST}y"] }
    assert_equal [["#{FEED}x"], ["#{LIST}y"]], SavedFeeds.saved_uris([old])
    assert_equal [[], []], SavedFeeds.saved_uris([])
  end

  test '自分のリストは全て取得して、モデレーション用のものを除く' do
    pages = { nil => { lists: [view("#{LIST}a", 'A'), view("#{LIST}m", 'M', purpose: 'app.bsky.graph.defs#modlist')], cursor: 'c' },
              'c' => { lists: [view("#{LIST}b", 'B')] } }
    result = fetch(v2(['list', "#{LIST}b"]), lists: ->(params) { pages.fetch(params[:cursor]) })
    assert_equal [{ type: :list, uri: "#{LIST}a", name: 'A' }, { type: :list, uri: "#{LIST}b", name: 'B' }], result
  end

  test 'フィードは25件ずつ問い合わせる' do
    sizes = []
    feeds = lambda do |params|
      sizes << params[:feeds].size
      { feeds: params[:feeds].map { |uri| view(uri, uri) } }
    end
    assert_equal 30, fetch(v2(*30.times.map { |i| ['feed', "#{FEED}#{i}"] }), feeds:).size
    assert_equal [25, 5], sizes
  end

  test '同じ名前のものは、作った人で区別する' do
    result = fetch(v2(*%w[a b c].map { |id| ['feed', FEED + id] }), feeds: ->(p) { { feeds: p[:feeds].map { |uri| view(uri, uri.end_with?('c') ? '猫' : '犬') } } })
    assert_equal ['犬 (@a.test)', '犬 (@b.test)', '猫'], result.map { |x| x[:name] }
  end

  test '削除されたリストだけを無視して、それ以外の失敗は伝える' do
    prefs = v2(['list', "#{LIST}a"])
    assert_equal [], fetch(prefs, list: ->(_) { raise APIError.new(400, 'InvalidRequest', 'List not found') })
    assert_raise(APIError) { fetch(prefs, list: ->(_) { raise APIError.new(502, 'UpstreamFailure', '') }) }
    assert_raise(SessionExpiredError) { fetch(prefs, list: ->(_) { raise SessionExpiredError.new(400, 'ExpiredToken', '') }) }
  end
end
