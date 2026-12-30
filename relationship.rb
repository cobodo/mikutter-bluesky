# frozen_string_literal: true

module Plugin::Bluesky
  # あるアカウントから見た、他のユーザとの関係。
  # following: フォローのレコードのURI。フォローしていなければnil
  # blocking: ブロックのレコードのURI。ブロックしていなければnil
  # muted_by_list, blocking_by_list: リストを使ってミュートやブロックをしていれば、そのリストの名前
  Relationship = Data.define(:following, :followed_by, :muted, :muted_by_list, :blocking, :blocking_by_list, :blocked_by) do
    # ==== Args
    # [viewer] APIのviewerState。なければnil
    def self.build(viewer)
      viewer ||= {}
      new(following: viewer[:following], followed_by: !!viewer[:followedBy],
          muted: !!viewer[:muted], muted_by_list: viewer.dig(:mutedByList, :name),
          blocking: viewer[:blocking], blocking_by_list: viewer.dig(:blockingByList, :name),
          blocked_by: !!viewer[:blockedBy])
    end

    def following? = !!following
    def followed_by? = followed_by
    def muted? = muted
    def blocking? = !!(blocking || blocking_by_list)
    def blocked_by? = blocked_by
  end
end
