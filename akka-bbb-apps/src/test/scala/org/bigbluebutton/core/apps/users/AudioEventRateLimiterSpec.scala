package org.bigbluebutton.core.apps.users

import org.scalatest.flatspec.AnyFlatSpec

import scala.concurrent.duration._

class AudioEventRateLimiterSpec extends AnyFlatSpec {
  private val window = 2.seconds.toNanos

  behavior of "AudioEventRateLimiter"

  it should "allow a burst of eight events per participant" in {
    val limiter = new AudioEventRateLimiter(8, window)

    (0L until 8L).foreach(now => assert(limiter.allow("first", now)))
    assert(!limiter.allow("first", 8L))
    assert(limiter.allow("second", 8L))
  }

  it should "open one slot as each accepted event leaves the rolling window" in {
    val limiter = new AudioEventRateLimiter(8, window)

    (0L until 8L).foreach(now => assert(limiter.allow("participant", now)))
    assert(!limiter.allow("participant", window - 1L))
    assert(limiter.allow("participant", window))
    assert(!limiter.allow("participant", window))
    assert(limiter.allow("participant", window + 1L))
  }

  it should "evict inactive participants even when an older entry was refreshed" in {
    val limiter = new AudioEventRateLimiter(8, window)

    assert(limiter.allow("refreshed", 0L))
    assert(limiter.allow("inactive", 1L))
    assert(limiter.allow("refreshed", 2L))
    assert(limiter.trackedParticipantCount == 2)

    assert(limiter.allow("new", window + 1L))
    assert(limiter.trackedParticipantCount == 2)
    assert(limiter.allow("new", window + 2L))
    assert(limiter.trackedParticipantCount == 1)
  }

  it should "use the configured limit and window" in {
    val customWindow = 100.millis.toNanos
    val limiter = new AudioEventRateLimiter(1, customWindow)

    assert(limiter.allow("participant", 0L))
    assert(!limiter.allow("participant", customWindow - 1L))
    assert(limiter.allow("participant", customWindow))
  }
}
