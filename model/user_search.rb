# frozen_string_literal: true

module Plugin::Bluesky
  # Quick Stepの候補に表示する、ユーザの検索
  class UserSearch < Diva::Model
    register :bluesky_user_search, name: Plugin[:bluesky]._('ユーザ検索')

    field.string :query, required: true
    field.has :world, World, required: true

    def title
      Plugin[:bluesky]._('%{world}でユーザを検索') % { world: world.title }
    end

    def path
      "/#{world.did}/#{CGI.escape(query)}"
    end
  end
end
