package org.bigbluebutton.core.models

import org.bigbluebutton.common2.domain.RecordProp
import org.bigbluebutton.common2.msgs._
import org.bigbluebutton.common2.util.JsonUtil
import org.bigbluebutton.core.api.LiveKitMintTimeoutInternalMsg
import org.bigbluebutton.core.running.HandlerHelpers
import org.scalatest.flatspec.AnyFlatSpec

class OriginalAudioSpec extends AnyFlatSpec {
  private val decoder = new Deserializer {}
  private val policy = RecordProp(true, false, true, false, false)

  private def readPolicy(name: String, json: String) = {
    val envelope = JsonUtil.toJson(BbbCoreEnvelope(name, Map("sender" -> "test")))
    val message = s"""{"envelope":$envelope,"core":{"body":{"props":{"recordProp":$json}}}}"""
    val node = decoder.toBbbCommonEnvJsNodeMsg(message).get.core.at("/body/props/recordProp")
    JsonUtil.fromJson[RecordProp](node.toString)
  }

  "The recording policy" should "keep the legacy payload when disabled and accept it on both message paths" in {
    val legacy = JsonUtil.toJson(policy)
    assert(!legacy.contains("recordOriginalAudio"))
    val enabled = policy.copy(recordOriginalAudio = true)
    for (name <- Seq(CreateMeetingReqMsg.NAME, MeetingCreatedEvtMsg.NAME)) {
      assert(readPolicy(name, legacy).get == policy)
      assert(readPolicy(name, JsonUtil.toJson(enabled)).get == enabled)
    }
  }

  it should "keep other recording fields mandatory" in {
    val incomplete = JsonUtil.toJson(policy).replace(""","keepEvents":false""", "")
    assert(readPolicy(CreateMeetingReqMsg.NAME, incomplete).isFailure)
  }

  private val grant = HandlerHelpers.buildOriginalAudioGrant("group")
  private val request = LiveKitMembership("user", grant.room, HandlerHelpers.OriginalAudioPurpose,
    grant, LiveKitParticipantMetadata("group", "voice"), None, mintNonce = 42L)

  "An original audio request" should "stop retrying after two retries, a response or a replacement" in {
    val first = LiveKitMintTimeoutInternalMsg(request.userId, request.roomName, request.mintNonce)
    val second = first.nextAttempt.get
    val third = second.nextAttempt.get
    assert(third.nextAttempt.isEmpty)
    assert(request.awaitingToken(third.mintNonce))
    assert(!request.copy(token = Some("received")).awaitingToken(second.mintNonce))
    assert(!request.copy(mintNonce = 43L).awaitingToken(second.mintNonce))
  }

  "Ending a breakout" should "remove both rooms for all listeners and leave the parent room intact" in {
    val parent = HandlerHelpers.originalAudioRoom("parent")
    val rooms = scala.collection.mutable.Set("group", "audio-original:group", parent, "parent", "other")
    val memberships = new LiveKitMemberships("parent") {
      override private[models] def deleteByRoom(room: String): Vector[LiveKitMembership] = {
        rooms.remove(room)
        Vector.empty
      }
    }
    HandlerHelpers.removeBreakoutMemberships(memberships, "group")
    HandlerHelpers.removeBreakoutMemberships(memberships, "group")
    assert(rooms == Set(parent, "parent", "other"))
  }
}
