# frozen_string_literal: true

require_relative 'helper'
require_relative '../refresh_schedule'

class TestRefreshSchedule < Test::Unit::TestCase
  def setup
    @schedule = Plugin::Bluesky::RefreshSchedule.new
  end

  def test_waits_for_the_post_to_be_indexed
    assert_equal(2, @schedule.signal(100))
  end

  def test_signals_are_merged_while_waiting
    @schedule.signal(100)
    assert_nil(@schedule.signal(101))
  end

  def test_no_more_refresh_if_no_recent_signal
    @schedule.signal(100)
    assert_nil(@schedule.start(102))
  end

  def test_refresh_again_if_signaled_just_before
    @schedule.signal(100)
    @schedule.signal(101.5)
    assert_equal(5, @schedule.start(102))
    assert_nil(@schedule.signal(103))
    assert_nil(@schedule.start(107))
  end

  def test_keeps_interval
    @schedule.signal(100)
    @schedule.start(102)
    assert_equal(4, @schedule.signal(103))
    @schedule.start(107)
    assert_equal(2, @schedule.signal(120))
  end
end
