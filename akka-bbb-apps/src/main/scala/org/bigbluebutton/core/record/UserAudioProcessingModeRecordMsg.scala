package org.bigbluebutton.core.record

import org.bigbluebutton.common2.msgs.BbbCoreMsg

object UserAudioProcessingModeRecordMsg { val NAME = "UserAudioProcessingModeRecordMsg" }
case class UserAudioProcessingModeRecordMsg(meetingId: String, participant: String, mode: String) extends BbbCoreMsg
