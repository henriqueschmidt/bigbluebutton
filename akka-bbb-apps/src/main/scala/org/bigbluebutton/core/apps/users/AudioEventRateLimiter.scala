package org.bigbluebutton.core.apps.users

import scala.collection.mutable

private[core] final class AudioEventRateLimiter(maxEvents: Int, windowNanos: Long) {
  require(maxEvents > 0 && windowNanos > 0, "Audio event rate limit and window must be positive")

  // Each entry has at least one accepted event. Reinsert on acceptance so the
  // actor can evict inactive participants by scanning only the oldest entries.
  private val userTimestamps = mutable.LinkedHashMap.empty[String, Vector[Long]]

  private[users] def trackedParticipantCount: Int = userTimestamps.size

  def allow(userId: String, now: Long): Boolean = {
    val expiredUsers = userTimestamps.iterator
      .takeWhile { case (_, timestamps) => now - timestamps.last >= windowNanos }
      .map(_._1).toList
    expiredUsers.foreach(userTimestamps.remove)

    val recent = userTimestamps.getOrElse(userId, Vector.empty)
      .dropWhile(timestamp => now - timestamp >= windowNanos)
    if (recent.size >= maxEvents) {
      false
    } else {
      userTimestamps.remove(userId)
      userTimestamps.update(userId, recent :+ now)
      true
    }
  }
}
