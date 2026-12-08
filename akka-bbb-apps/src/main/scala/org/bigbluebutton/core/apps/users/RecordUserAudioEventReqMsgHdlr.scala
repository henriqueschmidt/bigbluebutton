package org.bigbluebutton.core.apps.users

import org.bigbluebutton.common2.msgs._
import org.bigbluebutton.core.domain.MeetingState2x
import org.bigbluebutton.core.models.{ LiveKitMemberships, Users2x }
import org.bigbluebutton.core.record.{ AudioProcessingModes, UserAudioProcessingModeRecordMsg }
import org.bigbluebutton.core.running.{ LiveMeeting, OutMsgRouter }

trait RecordUserAudioEventReqMsgHdlr {
  this: UsersApp =>

  val liveMeeting: LiveMeeting
  val outGW: OutMsgRouter

  def handleRecordUserAudioEventReqMsg(msg: RecordUserAudioEventReqMsg, state: MeetingState2x): Unit = {
    val policy = liveMeeting.props.recordProp
    val room = msg.body.room
    val userId = msg.header.userId
    val ownRoom = room == liveMeeting.props.meetingProp.intId
    val recorded = if (ownRoom) policy.record else {
      state.breakout.exists(breakouts => breakouts.record && breakouts.find(room).isDefined)
    }
    def authorized = ownRoom ||
      LiveKitMemberships.findByUserAndRoom(liveMeeting.liveKitMemberships, userId, room)
        .exists(membership => membership.purpose == "breakout-listen" && membership.token.isDefined)

    val rejection = if (msg.body.event != "AudioProcessingModeChangedEvent") Some("unsupported event")
    else if (!AudioProcessingModes.capturedModes.contains(msg.body.mode)) Some("unsupported mode")
    else if (!recorded) Some("target meeting is not recordable")
    else if (!authorized) Some("missing authorized breakout membership")
    else if (Users2x.findWithIntId(liveMeeting.users2x, userId).isEmpty) Some("unknown participant")
    else if (!allowAudioModeEvent(userId, System.nanoTime())) Some("participant rate limit exceeded")
    else None

    rejection match {
      case Some(reason) =>
        log.debug("Dropping audio processing mode event for user {} in meeting {}: {}", userId, room, reason)
      case None =>
        log.debug("Recording audio processing mode {} for user {} in meeting {}", msg.body.mode, userId, room)
        val event = UserAudioProcessingModeRecordMsg(meetingId = room, participant = userId, mode = msg.body.mode)
        val envelope = BbbCoreEnvelope(UserAudioProcessingModeRecordMsg.NAME, Map.empty)
        outGW.recordOnly(BbbCommonEnvCoreMsg(envelope, event))
    }
  }
}
