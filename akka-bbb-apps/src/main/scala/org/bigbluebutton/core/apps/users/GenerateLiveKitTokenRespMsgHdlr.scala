package org.bigbluebutton.core.apps.users

import org.apache.pekko.actor.Cancellable
import org.bigbluebutton.common2.msgs._
import org.bigbluebutton.core.api.{ LiveKitMintTimeoutInternalMsg, LiveKitTokenRefreshInternalMsg }
import org.bigbluebutton.core.models.{ LiveKitMembership, LiveKitMemberships, RegisteredUsers }
import org.bigbluebutton.core.running.{ HandlerHelpers, LiveMeeting, MeetingActor, OutMsgRouter }
import org.bigbluebutton.core2.message.senders.MsgBuilder

import scala.concurrent.duration._

trait GenerateLiveKitTokenRespMsgHdlr {
  this: MeetingActor =>

  val liveMeeting: LiveMeeting
  val outGW: OutMsgRouter

  // One LK token refresh timer per (userId, roomName)
  private var liveKitRefreshTimers: Map[(String, String), Cancellable] = Map()

  private[core] def requestLiveKitMembershipToken(membership: LiveKitMembership, userName: String): Unit = {
    val pending = membership.copy(mintNonce = System.nanoTime())
    LiveKitMemberships.add(liveMeeting.liveKitMemberships, pending)
    sendTokenRequest(pending, userName)
    if (pending.purpose == "breakout-listen" || pending.purpose == HandlerHelpers.OriginalAudioPurpose) {
      scheduleMintTimeout(LiveKitMintTimeoutInternalMsg(pending.userId, pending.roomName, pending.mintNonce))
    }
  }

  private def sendTokenRequest(m: LiveKitMembership, userName: String): Unit = {
    outGW.send(MsgBuilder.buildGenerateLiveKitTokenReqMsg(
      liveMeeting.props.meetingProp.intId, m.userId, userName, m.roomRef, m.grant, m.metadata
    ))
  }

  private def scheduleMintTimeout(msg: LiveKitMintTimeoutInternalMsg): Unit = {
    import context.dispatcher
    context.system.scheduler.scheduleOnce(msg.timeoutSeconds.seconds, self, msg)
  }

  def handleLiveKitMintTimeoutInternalMsg(msg: LiveKitMintTimeoutInternalMsg): Unit = {
    // A return and rejoin can reuse the room name while the old timeout is pending.
    LiveKitMemberships.findByUserAndRoom(liveMeeting.liveKitMemberships, msg.userId, msg.roomName)
      .filter(_.matchesMint(msg.mintNonce)).foreach { m =>
        log.warning("LiveKit token request timed out for user={} room={} purpose={} attempt={}",
          m.userId, m.roomName, m.purpose, msg.attempt)
        if (m.purpose == "breakout-listen") {
          livekitClearTransferredUser(m.userId, m.roomName)
        } else if (m.purpose == HandlerHelpers.OriginalAudioPurpose) {
          for {
            retry <- msg.nextAttempt
            user <- RegisteredUsers.findWithUserId(m.userId, liveMeeting.registeredUsers)
          } {
            sendTokenRequest(m, user.name)
            scheduleMintTimeout(retry)
          }
        }
      }
  }

  def handleGenerateLiveKitTokenRespMsg(msg: GenerateLiveKitTokenRespMsg) {
    val userId = msg.header.userId
    val roomRef = msg.body.roomRef
    val token = msg.body.token

    LiveKitMemberships.setToken(
      liveMeeting.liveKitMemberships,
      userId,
      roomRef.roomName,
      token
    ) match {
        case Some(m) =>
          scheduleLiveKitTokenRefresh(m, msg.body.ttlSec)
        case None =>
          log.warning(
            "GenerateLiveKitTokenRespMsg: no matching membership for userId={}, roomName={}, purpose={}",
            userId, roomRef.roomName, roomRef.purpose
          )
      }
  }

  // Each successful response arms the next refresh at 75% of the token's TTL.
  private def scheduleLiveKitTokenRefresh(m: LiveKitMembership, ttlSec: Int): Unit = {
    import context.dispatcher
    val key = (m.userId, m.roomName)
    val interval = math.max((ttlSec * 0.75).toLong, 30L).seconds
    liveKitRefreshTimers.get(key).foreach(_.cancel())
    liveKitRefreshTimers += key -> context.system.scheduler.scheduleOnce(
      interval,
      self,
      LiveKitTokenRefreshInternalMsg(m.userId, m.roomName, m.mintNonce)
    )
  }

  def handleLiveKitTokenRefreshInternalMsg(msg: LiveKitTokenRefreshInternalMsg): Unit = {
    val current = LiveKitMemberships.findByUserAndRoom(liveMeeting.liveKitMemberships, msg.userId, msg.roomName)
    // A cancelled tick may already be in the mailbox. Leave the new timer alone.
    if (current.forall(_.matchesMint(msg.mintNonce))) {
      liveKitRefreshTimers -= ((msg.userId, msg.roomName))
      current.foreach { m =>
        val userName = RegisteredUsers.findWithUserId(msg.userId, liveMeeting.registeredUsers)
          .map(_.name).getOrElse("")
        sendTokenRequest(m, userName)
        if (m.purpose == HandlerHelpers.OriginalAudioPurpose) {
          scheduleMintTimeout(LiveKitMintTimeoutInternalMsg(m.userId, m.roomName, m.mintNonce))
        }
      }
    }
  }
}
