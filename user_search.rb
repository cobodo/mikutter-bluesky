# frozen_string_literal: true

require_relative 'widget/user_list'

# ユーザの検索
Plugin.create(:bluesky) do
  filter_quickstep_query do |query, yielder|
    if query.match?(/[^[:space:]]/)
      Plugin.collect(:bluesky_worlds).each do |world|
        yielder << Plugin::Bluesky::UserSearch.new(query:, world:)
      end
    end
    [query, yielder]
  end

  intent Plugin::Bluesky::UserSearch, label: _('ユーザ検索') do |token|
    open_user_search(token.model.world, token.model.query)
  end

  # ユーザを検索して、結果をタブに表示する
  def open_user_search(world, query)
    list = Plugin::Bluesky::UserList.new(world)
    tab(:"bluesky_user_search_#{SecureRandom.uuid}", _('ユーザ「%{query}」の検索結果') % { query: }) do
      set_icon Skin[:search]
      set_deletable true
      temporary_tab true
      nativewidget list
      active!
    end
    world.search_users(query).next { |users|
      list.show_users(users)
    }.trap { |err|
      error err
      list.show_message(_('検索中にエラーが発生しました (%{error})') % { error: err.to_s })
    }
  end
end
