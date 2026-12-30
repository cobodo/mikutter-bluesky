# frozen_string_literal: true

module Plugin::Bluesky
  # フォローしているユーザの新しい投稿があったときに、ブロックを呼び出す。
  # 続けて投稿があったときは、間隔を空ける。
  # メソッドもブロックも、メインスレッドで呼び出す。
  class LiveUpdate
    def initialize(world, &refresh)
      @world = world
      @refresh = refresh
      @schedule = RefreshSchedule.new
    end

    def start
      return self if @jetstream
      world = @world
      jetstream = @jetstream = Jetstream.new(did: world.did, follows: -> { world.follow_dids(Jetstream::MAX_DIDS) }) do
        Delayer.new { arrived(jetstream) }
      end
      jetstream.start
      self
    end

    def stop
      @jetstream&.stop
      @jetstream = nil
      # 予定していた取得は取り消す
      @schedule = RefreshSchedule.new
      self
    end

    private

    def arrived(jetstream)
      reserve(@schedule.signal(now)) if @jetstream.equal?(jetstream)
    end

    def reserve(wait)
      return unless wait
      schedule = @schedule
      Delayer::Deferred.sleep(wait).next {
        # 待っている間に止められていたら、何もしない
        next unless schedule.equal?(@schedule)
        reserve(schedule.start(now))
        @refresh.call
      }.trap { |err| Delayer.new { raise err } }
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
