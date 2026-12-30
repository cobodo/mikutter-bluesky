# frozen_string_literal: true

module Plugin::Bluesky
  # 新着の知らせを受けて、いつタイムラインを取得するかを決める。
  # 知らせが続いても、短い間に何度も取得しないようにする。
  class RefreshSchedule
    DELAY = 2    # 投稿がタイムラインに反映されるまで待つ秒数
    INTERVAL = 5 # 取得する間隔の最小の秒数

    def initialize
      @scheduled = false
      @signaled_at = @started_at = -Float::INFINITY
    end

    # 新着の知らせがあったときに呼び出す
    # ==== Return
    # [Numeric] この秒数が経ってから、startを呼び出して取得する
    # [nil] 既に取得する予定があるので、何もしなくてよい
    def signal(now)
      @signaled_at = now
      return if @scheduled
      @scheduled = true
      [DELAY, @started_at + INTERVAL - now].max
    end

    # 取得を始めるときに呼び出す
    # ==== Return
    # [Numeric] 直前に知らせがあり、まだ反映されていないかもしれないので、この秒数の後にもう一度取得する
    # [nil] もう一度取得する必要はない
    def start(now)
      @scheduled = false
      @started_at = now
      signaled_at = @signaled_at
      return if now - signaled_at >= DELAY
      signal(now).tap { @signaled_at = signaled_at }
    end
  end
end
