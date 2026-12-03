package org.bigbluebutton.core.running

import org.bigbluebutton.common2.msgs.{ BbbCommonEnvCoreMsg }
import org.bigbluebutton.core.OutMessageGateway

class OutMsgRouter(record: Boolean, outGW: OutMessageGateway) {
  def send(msg: BbbCommonEnvCoreMsg): Unit = {
    outGW.send(msg)
    if (record) recordOnly(msg)
  }

  // The caller has already checked the recording policy of the destination meeting.
  def recordOnly(msg: BbbCommonEnvCoreMsg): Unit = outGW.record(msg)
}
